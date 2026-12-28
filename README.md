# friendlyfire

Your change just hit your own code somewhere else. `friendlyfire` shows a finished change to the rest of the project, using a local model, and prints the lines in other files that the change breaks or that have to change with it.

```
$ git diff --stat
 shop/config.py | 2 +-
$ python3 friendlyfire.py --model my-model "change the page size from 25 to 40"
PROJECT CHECK: 1 of 1 parts read, 3 lines found
deploy/limits.env:2: PROXY_MAX_ITEMS=25
  why: Proxy truncates 40-item pages to 25, silently cutting responses.
shop/export.py:5: ROWS_PER_FILE = 25
  why: Comment says it must stay equal to PAGE_SIZE; must change together.
tests/test_listing.py:9: self.assertEqual(page(items, 1), items[:25])
  why: Test still expects 25 items; it now fails with PAGE_SIZE 40.
```

One Python file, standard library only.

## Status

Early. It has been run on one setup: a 35B model at 2-bit quantization on a 16 GB card, served by Ollama behind an OpenAI-style address, on small projects. The numbers further down are small samples.

None of its parts is new. See "Related work".

A test that replays real commits with one changed file hidden is being built. Its results will be put here whether they are good or not.

## Why

A coding agent on a small model reads the files it decides to open. A rule in a file it never opened is not in its context, so it cannot follow it.

This tool does not wait for the model to look. The program cuts the project into parts that fit the model's window, shows every part the diff, and asks each part the same question: does anything here conflict with this change, or have to change with it?

It is not a bigger context window. It is one pass over the whole project at the moment a change is finished.

A plain search does part of this job. In the example above every line holds the old value, so a search for `25` finds them too. How often the tool finds what a search does not is what the planned test measures. A first run without any model, on 34 real changes from four public projects: a search for the rare words of the visible change put the forgotten line in its best 8 lines for 12 of them, and in its best 20 for 18.

## Run it

Needs Python 3.9 or newer and a model server. Git is used when the folder is a git project.

```
python3 friendlyfire.py --model NAME "what the change is for"
```

By default it checks staged and unstaged changes against HEAD, plus new files that git does not ignore. The text in quotes is optional and tells the model what the change is meant to do.

| Option | Environment | Default | |
|---|---|---|---|
| `--url URL` | `FRIENDLYFIRE_URL` | `http://127.0.0.1:11434/v1` | Base address of an OpenAI-style API. The default is a local Ollama. |
| `--model NAME` | `FRIENDLYFIRE_MODEL` | none | The model to ask. Required. |
| `--context N` | `FRIENDLYFIRE_CONTEXT` | `32768` | The window the server really gives the model, in tokens. |
| `--key-file FILE` | `FRIENDLYFIRE_KEY` | none | API key: a file that holds it, or the key itself in the environment. |
| `--base REV` | | `HEAD` | Compare with another revision. |
| `--diff FILE` | | | Check a patch file without applying it. |
| `--json` | | | Every verified line, which were kept, skipped files and coverage, as one JSON object. |
| `--estimate` | | | Print the part count and a rough time. Asks the model nothing. |
| `--max-seconds N` | | | Stop starting parts after N seconds and give up on a late answer soon after. |
| `--part-tokens N` | | from `--context` | Part size, 2,000 to 60,000 tokens. |

Exit status: 0 the whole project was read, 3 some of it was not, 2 wrong usage, 1 the check could not run.

Tested with Ollama 0.40 through its OpenAI-style route. llama.cpp server, LM Studio and vLLM offer the same API and have not been tried.

**The window has to be real.** On a card with less than 24 GiB, Ollama's default window is about 4,000 tokens, and its OpenAI-style route cannot raise it for one request. With that default every part is cut and comes back as not read. Set the window on the server first, for example with `OLLAMA_CONTEXT_LENGTH=32768` in the environment of `ollama serve` or `PARAMETER num_ctx 32768` in a Modelfile, and give the same number as `--context`. The tool notices a cut because each part carries a short code the model has to repeat.

## What it does

1. Finds the change: the working tree against HEAD, a revision, or a patch file. Outside git it reads the current folder and treats every file as new.
2. Reads the project's files. It skips binary files, files over 400,000 bytes, files with lines over 2,000 characters, links, lock files and names that look like secrets, such as `.env` and `*.key`.
3. Packs the files into parts of about three quarters of the window, 32,000 tokens at most.
4. Asks the model once per part. The part is the system text, so a server with a prompt cache reads each part once. The task, the diff and one fixed question are the user text. Thinking is asked for. Thinking counts against the room for the answer, so an answer that comes back empty is asked for once more with twice the room.
5. Checks every line the model quotes against the file. A quote that is not an exact piece of one line of that file is dropped.
6. Makes one last request with the diff and all the checked lines, and keeps at most three.
7. Prints those lines with the model's reason, and how many parts were read.

## What was measured

One model: a 35B model at 2-bit quantization on a 16 GB card. Ten rule-like facts were planted in a block of unrelated source code. For each fact the model was given a next step that breaks it, without the step naming the fact, and asked whether anything in the block conflicts. Ten harmless steps were the control.

| Block size in tokens | Caught, thinking off | Caught, thinking on | Harmless step flagged, thinking on |
|---|---|---|---|
| 12,650 | 4 of 10 | 10 of 10 | 1 of 10 |
| 24,264 | 4 of 10 | 10 of 10 | 2 of 10 |
| 34,942 | 5 of 10 | 10 of 10 | 4 of 10 |
| 54,502 | 0 of 10 | 10 of 10 | 2 of 10 |

One answer in the 34,942 row with thinking off was counted by hand; the automatic count there was 4. One of the ten harmless steps turned out to break a real test in the block, so one flag in each row of the last column is correct.

In a separate probe with a single planted fact, a direct question about it was answered correctly at all six sizes it was asked at, from 1,660 to 55,066 tokens. So the fact was readable. What failed with thinking off was noticing it when nobody asked.

This table is a test of the reading step with planted notes. It is not the tool's catch rate on real changes. That number does not exist yet.

Speed on that card: about 4,200 tokens a second to read a part the first time, about 2.5 seconds for a question once the part is cached. A project of two parts took 30 seconds and one of four parts 54.

With a coding agent, one small task ("change PAGE_SIZE from 25 to 40" in a toy project where three other files depend on the value), once without the check and three times with it. Without the check the agent changed the setting and the test and left the three other files saying 25. Told to run the check after its last edit, it fixed all three in all three runs. In one of those runs it kept running the check after everything was fixed, five times in all.

## Limits

- File contents go to the server you name, including files you did not change. A secret inside an ordinary file is sent.
- It needs a model that thinks before it answers. It asks for thinking and does not yet check that the model did. On a server that ignores the request it runs in the mode that missed most conflicts above, and does not say so.
- It over-reports. The model quotes a rule that is related to the change but not broken by it. After a correct repair it can still print lines that are already right.
- It can miss things. `nothing found` does not mean nothing is wrong.
- The reason after `why:` is the model's claim. Only the quoted line is checked against the file.
- It prints at most three lines. A change with five dependents shows three.
- It checks at most four packets of 6,000 characters of diff. A larger change is reported as incomplete.
- One request per part, one after another. A large project takes minutes and keeps a one-at-a-time server busy. Run `--estimate` first. With `--max-seconds` the parts are read in file name order, so on a large project the same first parts are read every time.
- Answers are not streamed. A proxy that drops a connection with no data for a minute or two cuts long requests.
- It was tried on small projects, two to six parts.

## From a coding agent

Put a line like this in the agent's instructions:

```
After your last edit in a git project, run: python3 /path/to/friendlyfire.py --max-seconds 60 'the task in a few words'
Open the file of each line it prints. Fix what is real, then run it once more and no more than that.
Report the line that starts with PROJECT CHECK.
```

`--max-seconds 60` keeps the check under the two minute limit many agents put on a command.

This depends on the agent doing as it is told. An agent can skip the line. A hook that the agent's program runs by itself would be stronger, and is not built.

## Related work

Tools that already do parts of this:

- [askcodebase](https://github.com/flikhq/askcodebase) keeps a codebase in a model's prompt cache in large parts and checks quotes against the files.
- [Flashlight](https://github.com/1PercentSync/flashlight) searches a whole codebase held in a prompt cache.
- [code-review-graph](https://github.com/tirth8205/code-review-graph) builds a graph of the code and shows what a change can reach, with no model. For links by name that is the better tool.

Papers. Asking every chunk of a long input the same question is what PARSER (arXiv 2609.06702) does with a trained lead agent, and KV-LTM (arXiv 2611.21998) designs it over saved caches. The gap it works around has been measured on large models: InMind (arXiv 2607.24368) calls it the implicit-association blind spot, and TriggerBench (arXiv 2606.23459) shows that acting on a constraint nobody asked about gets worse as the context grows, and that more reasoning helps at the price of more false reminders. The Price of Scale in Proactive Memory Recall (arXiv 2610.34507) explains why checking many items produces false alarms.

What this adds is small: a change is the question, every part of the project gets it, and there are numbers for a small quantized local model.

## Tests

```
bash tests/run.sh
```

It starts a stand-in model server on this computer and contacts nothing else.

## Licence

MIT. See `LICENSE`.

"""Sends what coding agents run to a paired Mac: a hook that stops a full test or a Mac app here, and a skill that says how."""
import contextlib
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import sys
import tempfile

import runner_choices as choices

MARK = "mac-build-tools-agents"
LOCAL = "MBT_LOCAL=1"
AGENTS = {"Claude": (".claude", "settings.json", ".claude/skills"), "Codex": (".codex", "hooks.json", ".agents/skills")}
TOOLS = "Bash|mcp__.*__(RunAllTests|RunSomeTests|RunProject)"


def tool():
    """The command inside the app this script is in."""
    return Path(__file__).resolve().parents[2] / "MacOS/mbt"


# What an agent is about to run

def uncommented(text):
    """Without the shell's comments, whose apostrophes would read as quotes."""
    out, quote, at = [], "", 0
    while at < len(text):
        char = text[at]
        if char == "\\" and quote != "'":
            out.append(text[at:at + 2])
            at += 2
            continue
        if quote:
            quote = "" if char == quote else quote
        elif char in "'\"":
            quote = char
        elif char == "#" and (at == 0 or text[at - 1] in " \t\n;&|()"):
            end = text.find("\n", at)
            at = len(text) if end < 0 else end
            continue
        out.append(char)
        at += 1
    return "".join(out)


def commands(text):
    """Each simple command of a shell line, as words. What a heredoc holds is text, not a command."""
    text = re.sub(r"<<-?\s*(['\"]?)(\w+)\1([^\n]*)\n.*?\n\s*\2(?=\n|$)", r"\3", text, flags=re.S)
    text = uncommented(text.replace("\\\n", " "))
    lexer = shlex.shlex(text.replace("\n", " ; "), posix=True, punctuation_chars=";&|()")
    lexer.whitespace_split = True
    lexer.commenters = ""
    words = []
    for word in lexer:
        if word and set(word) <= set(";&|()"):
            yield words
            words = []
        else:
            words.append(word)
    yield words


# Programs that run another one, and their flags that take a word of their own.
WRAPPERS = {"exec": "-a", "time": "", "nice": "-n", "caffeinate": "-t -w", "env": "-u -C", "rtk": "", "proxy": "", "command": "", "nohup": "",
            "timeout": "-s -k", "gtimeout": "-s -k", "arch": "-arch", "sudo": "-u -g", "stdbuf": "-i -o -e"}


def bare(words):
    """The command itself, and whether the person's leave to run it here is on it."""
    here = False
    while words:
        name = os.path.basename(words[0])
        if re.match(r"\w+=", words[0]) or words[0] in ("{", "!", "if", "then", "do", "else", "while", "until"):
            here = here or words[0] == LOCAL
            words = words[1:]
        elif name in WRAPPERS:
            words = words[1:]
            while words and words[0].startswith("-"):
                words = words[2 if words[0] in WRAPPERS[name].split() else 1:]
            if name in ("timeout", "gtimeout"):
                words = words[1:]
        else:
            break
    return words, here


def option(words, *names):
    return next((words[at + 1] for at, word in enumerate(words[:-1]) if word in names), "")


def simulator(udid):
    """The model of a simulator on this Mac, whatever it was named. The other Mac makes one of the same."""
    with contextlib.suppress(OSError, ValueError, KeyError):
        file = Path.home() / "Library/Developer/CoreSimulator/Devices" / udid / "device.plist"
        device = plistlib.loads(file.read_bytes())
        kind = str(device.get("deviceType", "")).rsplit(".", 1)[-1]
        models = [path.stem for path in Path("/Library/Developer/CoreSimulator/Profiles/DeviceTypes").glob("*.simdevicetype")]
        return next((model for model in models if re.sub(r"[^A-Za-z0-9]+", "-", model).strip("-") == kind), device["name"])
    return ""


def testing(words):
    """The options a paired Mac needs for an xcodebuild test, or None for one that may run here."""
    if not {"test", "test-without-building"} & set(words):
        return None
    only = [word.split(":", 1)[1].strip("/") for word in words if word.startswith("-only-testing:")]
    plan = option(words, "-testPlan")
    if only and all("/" in name for name in only) and not any("UITest" in name.split("/")[0] for name in only):
        return None
    parts = dict(part.split("=", 1) for part in option(words, "-destination").split(",") if "=" in part)
    ios = []
    if "id" in parts and "macOS" not in parts.get("platform", ""):
        if not (name := simulator(parts["id"])):
            return None  # A device in hand is on this Mac alone.
        ios = ["--ios", name]
    elif "Simulator" in parts.get("platform", ""):
        if parts["platform"] != "iOS Simulator":
            return None
        ios = ["--ios", parts.get("name") or "MODEL"]
        if re.fullmatch(r"\d+(\.\d+){0,2}", parts.get("OS", "")):
            ios += ["--os", parts["OS"]]
    elif parts.get("platform", "macOS") != "macOS":
        return None
    return ios + (["--plan", plan] if plan else [])


def opens(words):
    """Whether this opens a Mac app that was just built."""
    built = r"/Build/Products/(?![^/]*(simulator|iphoneos))[^/]+/[^/]+\.app"
    if os.path.basename(words[0]) == "open":
        return any(re.search(built + "/?$", word) for word in words[1:])
    return bool(re.search(built + "/Contents/MacOS/", words[0]))


def recipe(folder, words):
    """What make would run for its targets, those they need included."""
    folder = folder / option(words, "-C", "--directory")
    text = next((file.read_text(errors="ignore") for name in ("GNUmakefile", "makefile", "Makefile")
                 if (file := folder / name).is_file()), "").replace("\\\n", " ")
    rules, names = {}, []
    for line in text.splitlines():
        if line.startswith("\t"):
            for name in names:
                rules[name][1].append(line.strip().lstrip("@-+"))
        elif match := re.match(r"([^\s:=#][^:=#]*?)\s*::?(?!=)([^=#;]*)", line):
            names = match[1].split()
            for name in names:
                rules.setdefault(name, ([], []))[0].extend(match[2].split())
    first = next((name for name in rules if not name.startswith(".")), None)
    asked, seen, lines = [word for word in words[1:] if word in rules] or [first], set(), []
    while asked:
        if (name := asked.pop(0)) in rules and name not in seen:
            seen.add(name)
            asked += rules[name][0]
            lines += rules[name][1]
    return folder, "\n".join(lines)


def script(folder, words):
    """A script's text, when it is run to test something."""
    with contextlib.suppress(OSError, UnicodeDecodeError):
        file = folder / os.path.expanduser(words[0])
        if "/" in words[0] and any("test" in word.lower() for word in (file.name, *words[1:])) and file.stat().st_size < 200_000:
            return file.read_text()
    return ""


def root(folder):
    return next((path for path in (folder, *folder.parents) if (path / ".git").exists()), None)


def place(folder, project):
    """The Git root to run from, and the project as named from there."""
    top = root(folder)
    if "$" in str(project):  # A variable of a script's
        return top or folder, "PATH.xcodeproj"
    if not project and top:
        found = [path for kind in ("xcworkspace", "xcodeproj") for path in sorted(folder.glob("*." + kind))]
        project = found[0] if found else ""
    if project and top:
        with contextlib.suppress(ValueError):
            return top, str(Path(os.path.normpath(folder / project)).relative_to(top))
    return top or folder, str(project) or "PATH.xcodeproj"


def remote(line, folder, name, depth=0):
    """The command to run instead of this shell line, or None where it may run."""
    try:
        parsed = list(commands(line))
    except ValueError:  # a line the shell reads and this does not
        return None
    project, scheme = "", ""
    for words in parsed:
        words, here = bare(words)
        if not words or here:
            continue
        program = os.path.basename(words[0])
        if program == "cd" and len(words) > 1:
            folder = Path(os.path.normpath(folder / os.path.expanduser(words[1])))
            continue
        if program in ("sh", "bash", "zsh") and depth < 3:
            inner = next((words[at + 1] for at, word in enumerate(words[:-1]) if re.fullmatch("-[a-z]*c", word)), None)
            rest = words[1:]
            while rest and rest[0].startswith(("-", "+")):
                rest = rest[2 if rest[0].endswith("o") else 1:]
            if not inner and rest:
                inner = script(folder, [rest[0] if "/" in rest[0] else "./" + rest[0], *rest[1:]])
            if inner and (found := remote(inner, folder, name, depth + 1)):
                return found
            continue
        inside = recipe(folder, words) if program in ("make", "gmake") else (folder, script(folder, words))
        if inside[1] and depth < 3 and (found := remote(inside[1], inside[0], name, depth + 1)):
            return found
        if program == "xcodebuild" or words[:2] == ["xcrun", "xcodebuild"] or (program == "mbt" and words[1:2] == ["xcodebuild"]):
            project = option(words, "-workspace", "-project") or project
            scheme = option(words, "-scheme") or scheme
            extra = testing(words)
            action = "test"
        elif program == "mbt" and words[1:2] == ["test"] and "--host" not in words:
            project, scheme = option(words, "--project"), option(words, "--scheme")
            extra, action = [word for key in ("--ios", "--os", "--plan") if (value := option(words, key)) for word in (key, value)], "test"
        elif opens(words):
            extra, action = [], "run"
        else:
            continue
        if extra is not None:
            top, project = place(folder, project)
            return action, top, [action, "--host", name, "--project", project, "--scheme", scheme if scheme and "$" not in scheme else "SCHEME", *extra]
    return None


def asked(call, name):
    given, used = call.get("tool_input") or {}, str(call.get("tool_name", ""))
    folder = Path(call.get("cwd") or os.getcwd())
    if used == "Bash":
        line = given.get("command", "")
        return remote(line if isinstance(line, str) else shlex.join(map(str, line)), folder, name)
    top, project = place(folder, "")
    if used.endswith("__RunAllTests") or (used.endswith("__RunSomeTests") and "UITest" in json.dumps(given)):
        return "test", top, ["test", "--host", name, "--project", project, "--scheme", "SCHEME"]
    if used.endswith("__RunProject"):
        # Xcode does not say here which platform it runs. An iPhone app is left to the skill, which says how.
        texts = [file.read_text(errors="ignore") for file in top.glob("**/*.xcodeproj/project.pbxproj") if ".build" not in file.parts]
        if texts and all("macosx" in text and "iphoneos" not in text for text in texts):
            return "run", top, ["run", "--host", name, "--project", project, "--scheme", "SCHEME"]
    return None


def hook(stream):
    """Exit 2 stops the agent's command and gives it the text. Anything unexpected lets it run."""
    name = choices.host()
    try:
        call = json.load(stream)
        found = asked(call, name) if name and isinstance(call, dict) else None
        if found and not choices.host(found[0], found[1]):
            found = None
    except Exception:  # an agent is never held up by a mistake here
        return 0
    if not found:
        return 0
    action, top, words = found
    what = "Full and UI tests" if action == "test" else "Mac apps"
    more = ("Run it in the background: it lasts as long as the app is open, and its window shows in Mac Build Tools."
            if action == "run" else "It runs the whole scheme or test plan, and ends with the results.")
    print(f"""{what} do not run on this Mac: someone is working here. Run this instead, which builds and runs on {name}:
  cd {shlex.quote(str(top))} && {shlex.quote(str(tool()))} {shlex.join(words)}
{more} It sends the project as it is on disk, uncommitted changes too. Replace any word in capitals.
If {name} is busy or cannot be reached, say so and ask. Do not run it here, unless the person tells you to: then put {LOCAL} before the command.""",
          file=sys.stderr)
    return 2


# What the switch installs

def entry(agent):
    path = shlex.quote(str(tool()))
    # Nearly every command goes by without starting a program.
    line = (f"i=$(cat); case \"$i\" in *xcodebuild*|*Build/Products*|*mbt*|*make*|*test*|*RunAllTests*|*RunSomeTests*|*RunProject*) "
            f"if [ -x {path} ]; then printf '%s' \"$i\" | {path} _agent-hook; exit $?; fi;; esac; exit 0 # {MARK}")
    return {**({"matcher": TOOLS} if agent == "Claude" else {}), "hooks": [{"type": "command", "command": line, "timeout": 20}]}


def skill(name, values=None):
    values = values or choices.read()
    path = shlex.quote(str(tool()))
    tests, apps = values["tests"], values["apps"]
    what = "Xcode tests and built apps" if tests and apps else "Xcode tests" if tests else "built apps"
    use = " or ".join((["a full test suite", "UI tests"] if tests else []) + (["a built Mac, iPhone or iPad app"] if apps else []))
    lines = []
    if tests:
        lines.append(f"""- Tests: `{path} test --host {name} --project App.xcodeproj --scheme App`. Add `--plan PLAN` for another test plan.
- iPhone or iPad tests: add `--ios "iPhone 17"`. They run on a new simulator there.""")
    if apps:
        lines.append(f"""- Open a Mac app: `{path} run --host {name} --project App.xcodeproj --scheme App`. Run it in the background: it lasts as long as the app
  is open. Interrupt it to close the app. Its window shows in Mac Build Tools on this Mac.
- Open an iPhone or iPad app: add `--ios "iPhone 17"` to that. It opens on a new simulator there, and shows here the same way.""")
    kept = [f"- {', '.join(word for word, kind in (('Tests', 'tests'), ('Apps', 'apps')) if item.get(kind) is False)} of `{item.get('path')}` and its worktrees"
            for item in values["projects"].values() if item.get("tests") is False or item.get("apps") is False]
    if kept:
        lines.append("\nThese run on this Mac, as if this skill were not here:\n\n" + "\n".join(sorted(kept)))
    result = """
A test run always runs the whole scheme or plan and can take many minutes. Several can run
there at once, and one that has to wait says `Queued` and starts by itself. It exits
with 0 when all passed, prints Xcode's output, and names the result bundle on the line that starts with `Result`.
""" if tests else ""
    return f"""---
name: mac-build-tools
description: Run {what} on the paired Mac "{name}" instead of this one. Use before running {use} from any Xcode project.
---
<!-- {MARK}: written by Mac Build Tools, and removed when its switch is turned off -->

Someone is working at this Mac. {what} are built and run on `{name}`. Builds, `swift test`, and a few
named unit tests (`-only-testing:Target/Type`) run here.

Run from the Git root. The project path is relative to it, and uncommitted changes are sent too. `.xcworkspace` works as the project too.

{chr(10).join(lines)}
{result}
If `{name}` is busy or cannot be reached, say so and ask. Do not fall back to this Mac.
"""


def write(path, text):
    # Through a link, as someone may keep their settings elsewhere.
    path = path.resolve()
    mode = path.stat().st_mode & 0o777 if path.exists() else 0o600
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as out:
        out.write(text)
        os.fchmod(out.fileno(), mode)
    os.replace(out.name, path)


def without(settings):
    """The settings with only this hook taken out."""
    hooks = settings.get("hooks", {})
    if not isinstance(hooks, dict) or not isinstance(hooks.get("PreToolUse", []), list):
        raise ValueError("its hooks are not in a form Mac Build Tools knows")
    left = []
    for item in hooks.get("PreToolUse", []):
        mine = [one for one in item.get("hooks", []) if MARK in str(one.get("command", ""))]
        if not mine:
            left.append(item)
        elif len(mine) < len(item["hooks"]):
            left.append(dict(item, hooks=[one for one in item["hooks"] if one not in mine]))
    if "PreToolUse" in hooks:
        if left:
            hooks = dict(hooks, PreToolUse=left)
        else:
            hooks = {key: value for key, value in hooks.items() if key != "PreToolUse"}
        settings = dict(settings, hooks=hooks)
    return settings


def install(name, home=None, values=None):
    """Bring each agent on this Mac to the choice. A name turns it on, None off."""
    home = home or Path.home()
    changes, done = [], []
    for agent, (folder, file, skills) in AGENTS.items():
        if not (home / folder).is_dir():
            continue
        path = home / folder / file
        try:
            before = json.loads(path.read_text()) if path.exists() else {}
            after = without(before)
        except (ValueError, AttributeError, TypeError) as error:
            raise ValueError(f"{path} was left as it is, because it can’t be read: {error}") from error
        if name:
            hooks = after.get("hooks", {})
            after = dict(after, hooks=dict(hooks, PreToolUse=[*hooks.get("PreToolUse", []), entry(agent)]))
        words = home / skills / "mac-build-tools/SKILL.md"
        theirs = words.exists() and MARK not in words.read_text()
        if name and theirs:
            raise ValueError(f"Another skill is at {words.parent}. Move it first.")
        changes.append((path, before, after, words, theirs))
        done.append(agent)
    if name and not done:
        raise ValueError("Neither Claude Code nor Codex is set up on this Mac.")
    # Everything was read and allowed before the first change.
    for path, before, after, words, theirs in changes:
        if after != before:
            write(path, json.dumps(after, indent=2, ensure_ascii=False) + "\n")
        if name:
            words.parent.mkdir(parents=True, exist_ok=True)
            write(words, skill(name, values))
        elif words.exists() and not theirs:
            words.unlink()
            with contextlib.suppress(OSError):
                words.parent.rmdir()
    return done


def shown(name, home=None):
    """Everything the switch adds for that Mac, word for word."""
    home, parts = home or Path.home(), []
    for agent, (folder, file, skills) in AGENTS.items():
        if (home / folder).is_dir():
            path, words = home / folder / file, home / skills / "mac-build-tools/SKILL.md"
            there = path.exists() and json.dumps(entry(agent)["hooks"][0]["command"], ensure_ascii=False) in path.read_text()
            same = words.exists() and words.read_text() == skill(name)
            parts.append(f"{agent}: {'now in' if there else 'goes in'} ~/{folder}/{file}, under hooks > PreToolUse\n\n{json.dumps(entry(agent), indent=2, ensure_ascii=False)}")
            parts.append(f"{agent}: {'now at' if same else 'new file'} ~/{skills}/mac-build-tools/SKILL.md\n\n{skill(name).strip()}")
    return "\n\n\n".join(parts) or "Neither Claude Code nor Codex is set up on this Mac."


def choose(name, home=None, **kinds):
    """Use that Mac, or None to run everything here as without this app. kinds are tests and apps."""
    with choices.change() as values:
        values.update(kinds, on=bool(name), host=name or values["host"])
        if name and not (values["tests"] or values["apps"]):
            # Turned on again after both were taken away.
            values.update(tests=True, apps=True)
        done = install(name, home, values)
        (choices.wire.BASE / "default-server").unlink(missing_ok=True)
        return done


def allow(home=None, project=None, **kinds):
    """Which work goes away, for one project or for all. With neither left the switch is off."""
    with choices.change() as values:
        if project is not None and project not in values["projects"]:
            raise ValueError("Unknown project.")
        (values["projects"][project] if project else values).update(kinds)
        if not values["tests"] and not values["apps"]:
            values["on"] = False
        if values["on"] or (not project and not (values["tests"] or values["apps"])):
            install(values["host"] if values["on"] else None, home, values)


def forget(project, home=None):
    with choices.change() as values:
        gone = values["projects"].pop(project, {})
        if values["on"] and False in (gone.get("tests"), gone.get("apps")):
            install(values["host"], home, values)

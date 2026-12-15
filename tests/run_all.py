"""Runs every test that can run on this machine:  python tests/run_all.py

1. The Python unit tests (tests/test_*.py).
2. A syntax check of every Lua file under extension/ and tests/.
3. The end-to-end test, tests/e2e.lua.

Parts 2 and 3 run inside Aseprite, in batch mode (no window is opened). Each of
those runs gets a fresh temporary folder as ASEPRITE_USER_FOLDER and as its home
folder, so the person's real Aseprite settings and shared folder are never read
or changed, and the end-to-end
test gets a fresh temporary shared folder. When Aseprite is not installed the
two parts are skipped with a message, and the rest still counts.

Aseprite is looked for in the ASEPRITE environment variable first (the program
file, or a command on the PATH), then on the PATH, then in the usual install
places on Windows, macOS and Linux, including Steam libraries.

Options:
  --tmp FOLDER   make the temporary files below FOLDER instead of the system's
  --keep         leave the temporary files in place afterwards
  -v             print the whole output of every part

Exit status: 0 when nothing failed (a skipped part is not a failure), else 1.
"""

import argparse
import os
import re
import shutil
import string
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EXTENSION = os.path.join(ROOT, "extension")
TESTS = os.path.join(ROOT, "tests")
TIMEOUT = 600  # seconds for one part; the whole run normally takes a few

PASS, FAIL, SKIP = "PASS", "FAIL", "SKIP"

# Compiles every Lua file named in a list file without running any of them.
SYNTAX_CHECK = r"""
local list = assert(io.open(app.params.list, "rb"))
local files, errors = 0, 0
for path in list:lines() do
  path = path:gsub("\r$", "")
  if path ~= "" then
    files = files + 1
    local chunk, err = loadfile(path)
    if not chunk then
      errors = errors + 1
      print("SYNTAX ERROR: " .. tostring(err))
    end
  end
end
list:close()
print(string.format("SYNTAX: %d files, %d errors", files, errors))
"""


# Finding Aseprite -----------------------------------------------------------------
def steam_libraries(steam):
    """The Steam folder itself and every extra library its libraryfolders.vdf names."""
    yield steam
    listing = os.path.join(steam, "steamapps", "libraryfolders.vdf")
    try:
        with open(listing, encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except OSError:
        return
    for path in re.findall(r'"path"\s*"([^"]+)"', text):
        yield path.replace("\\\\", "\\")


def install_places():
    home = os.path.expanduser("~")
    if sys.platform == "win32":
        game = os.path.join("steamapps", "common", "Aseprite", "Aseprite.exe")
        for variable in ("ProgramFiles", "ProgramW6432", "ProgramFiles(x86)"):
            base = os.environ.get(variable)
            if base:
                yield os.path.join(base, "Aseprite", "Aseprite.exe")
                for library in steam_libraries(os.path.join(base, "Steam")):
                    yield os.path.join(library, game)
        for letter in string.ascii_uppercase:
            drive = letter + ":\\"
            if os.path.isdir(drive):
                for library in ("SteamLibrary", "Steam", os.path.join("Games", "Steam")):
                    yield os.path.join(drive, library, game)
    elif sys.platform == "darwin":
        program = os.path.join("Aseprite.app", "Contents", "MacOS", "aseprite")
        yield os.path.join("/Applications", program)
        yield os.path.join(home, "Applications", program)
        steam = os.path.join(home, "Library", "Application Support", "Steam")
        for library in steam_libraries(steam):
            yield os.path.join(library, "steamapps", "common", "Aseprite", program)
    else:
        for folder in ("/usr/bin", "/usr/local/bin", "/opt/aseprite/bin", os.path.join(home, ".local", "bin")):
            yield os.path.join(folder, "aseprite")
        for steam in (os.path.join(home, ".steam", "steam"),
                      os.path.join(home, ".local", "share", "Steam"),
                      os.path.join(home, ".var", "app", "com.valvesoftware.Steam", ".local", "share", "Steam")):
            for library in steam_libraries(steam):
                yield os.path.join(library, "steamapps", "common", "Aseprite", "aseprite")


def find_aseprite():
    """Returns (program, problem): the program file, or None and why there is none."""
    named = os.environ.get("ASEPRITE", "").strip().strip('"')
    if named:
        if os.path.isfile(named):
            return named, None
        found = shutil.which(named)
        if found:
            return found, None
        return None, "the ASEPRITE environment variable names '%s', which is not a program on this machine" % named
    found = shutil.which("aseprite") or shutil.which("Aseprite")
    if found:
        return found, None
    for place in install_places():
        if os.path.isfile(place):
            return place, None
    return None, None


# Running the parts ------------------------------------------------------------------
def text_of(data):
    return (data or b"").decode("utf-8", "replace").replace("\r\n", "\n")


def run(args, env, cwd):
    """Runs a program to its end. Returns its output as text, with a last line saying so if it did not end well."""
    try:
        done = subprocess.run(args, env=env, cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, timeout=TIMEOUT)
    except subprocess.TimeoutExpired as late:
        return text_of(late.output) + "\n(stopped: no end after %d seconds)" % TIMEOUT, None
    except OSError as problem:
        return "(could not be started: %s)" % problem, None
    return text_of(done.stdout), done.returncode


def tail(output, count=15):
    lines = [line for line in output.splitlines() if line.strip()]
    return lines[-count:]


def python_tests(base):
    # Nothing is written into the repository: no bytecode, and temporary files go to `base`.
    env = dict(os.environ, TMPDIR=base, TEMP=base, TMP=base, PYTHONDONTWRITEBYTECODE="1")
    output, code = run([sys.executable, "-m", "unittest", "discover", "-s", "tests", "-p", "test_*.py"], env, ROOT)
    ran = re.search(r"^Ran (\d+) tests?", output, re.MULTILINE)
    count = int(ran.group(1)) if ran else 0
    if code == 0 and count > 0:
        return PASS, "%d tests" % count, [], output
    verdict = re.search(r"^FAILED.*$", output, re.MULTILINE)
    headline = "%d tests, %s" % (count, verdict.group(0) if verdict else "did not finish (exit status %s)" % code)
    named = [line for line in output.splitlines() if line.startswith(("FAIL:", "ERROR:"))]
    return FAIL, headline, named or tail(output), output


def run_in_aseprite(aseprite, folder, script, params):
    """One batch-mode run with settings of its own. Every --script-param has to come before --script."""
    settings = os.path.join(folder, "aseprite-settings")
    os.makedirs(settings)
    args = [aseprite, "-b"]
    for key, value in params:
        args += ["--script-param", "%s=%s" % (key, value)]
    args += ["--script", script]
    # A home folder of its own too, so that nothing a test does can reach the person's real
    # default shared folder (BitBrain in their home folder).
    home = os.path.join(folder, "home")
    os.makedirs(home)
    env = dict(os.environ, ASEPRITE_USER_FOLDER=settings, TMPDIR=folder, TEMP=folder, TMP=folder,
               HOME=home, USERPROFILE=home)
    return run(args, env, folder)[0]


def lua_files():
    found = []
    for top in (EXTENSION, TESTS):
        for folder, _, names in os.walk(top):
            found += [os.path.join(folder, name) for name in names if name.endswith(".lua")]
    return sorted(found)


def lua_syntax(aseprite, base):
    folder = tempfile.mkdtemp(prefix="syntax-", dir=base)
    files = lua_files()
    listing = os.path.join(folder, "lua-files.txt")
    script = os.path.join(folder, "syntax_check.lua")
    with open(listing, "w", encoding="utf-8", newline="\n") as handle:
        handle.write("\n".join(files) + "\n")
    with open(script, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(SYNTAX_CHECK.lstrip())
    output = run_in_aseprite(aseprite, folder, script, [("list", listing)])
    last = re.search(r"^SYNTAX: (\d+) files, (\d+) errors$", output, re.MULTILINE)
    if not last:
        return FAIL, "the check did not finish", tail(output), output
    checked, errors = int(last.group(1)), int(last.group(2))
    if errors == 0 and checked == len(files) and checked > 0:
        return PASS, "%d files" % checked, [], output
    lines = [line for line in output.splitlines() if line.startswith("SYNTAX ERROR:")]
    if checked != len(files):
        lines.append("%d files were listed but %d were checked" % (len(files), checked))
    return FAIL, "%d files, %d with errors" % (checked, errors), lines, output


def end_to_end(aseprite, base):
    folder = tempfile.mkdtemp(prefix="e2e-", dir=base)
    params = [("root", os.path.join(folder, "shared")),  # not made here: connecting creates it
              ("ext", EXTENSION),
              ("work", os.path.join(folder, "files")),
              ("fixtures", os.path.join(TESTS, "fixtures"))]
    # A stand-in AI service on this machine, for the API key path: no key or network needed.
    sys.path.insert(0, TESTS)
    import fake_service
    server, address = fake_service.start()
    try:
        output = run_in_aseprite(aseprite, folder, os.path.join(TESTS, "e2e.lua"), params + [("api", address)])
    finally:
        server.shutdown()
    failures = [line for line in output.splitlines() if line.startswith("FAIL:")]
    last = re.search(r"^E2E (PASS|FAIL): (\d+) passed, (\d+) failed$", output, re.MULTILINE)
    if not last:
        return FAIL, "the test did not finish", failures + tail(output, 5), output
    headline = "%s passed, %s failed" % (last.group(2), last.group(3))
    if last.group(1) == "PASS" and int(last.group(2)) > 0 and not failures:
        return PASS, headline, [], output
    return FAIL, headline, failures, output


# The run ----------------------------------------------------------------------------
def report(name, result, verbose):
    status, headline, lines, output = result
    print("[%s] %s: %s" % (status, name, headline), flush=True)
    for line in (output.splitlines() if verbose else lines):
        print("       " + line)
    return status


def main():
    parser = argparse.ArgumentParser(description="Run the BitBrain tests that can run on this machine.")
    parser.add_argument("--tmp", metavar="FOLDER", help="make the temporary files below this folder")
    parser.add_argument("--keep", action="store_true", help="leave the temporary files in place afterwards")
    parser.add_argument("-v", "--verbose", action="store_true", help="print the whole output of every part")
    options = parser.parse_args()
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(errors="replace")

    if options.tmp:
        os.makedirs(options.tmp, exist_ok=True)
    base = tempfile.mkdtemp(prefix="bitbrain-tests-", dir=options.tmp and os.path.abspath(options.tmp))
    aseprite, problem = find_aseprite()
    print("BitBrain tests")
    print("Aseprite: %s" % (aseprite or "not found"))
    print("Temporary files: %s%s" % (base, "" if options.keep else " (removed afterwards)"), flush=True)

    statuses = []
    try:
        statuses.append(report("Python unit tests", python_tests(base), options.verbose))
        for name, part in (("Lua syntax", lua_syntax), ("End-to-end in Aseprite", end_to_end)):
            if aseprite:
                result = part(aseprite, base)
            elif problem:
                result = (FAIL, problem, [], "")
            else:
                result = (SKIP, "Aseprite was not found. Install it, or set the ASEPRITE environment variable "
                                "to its program file, to run this part.", [], "")
            statuses.append(report(name, result, options.verbose))
    finally:
        if not options.keep:
            shutil.rmtree(base, ignore_errors=True)

    print("\n%d passed, %d failed, %d skipped" % tuple(statuses.count(s) for s in (PASS, FAIL, SKIP)))
    return 1 if FAIL in statuses else 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env bash
# Vérifie les règles anti-fuite des workflows Shorebird/Fastlane.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ -d "$ROOT/docs" ]; then
  echo "FAIL: dossier docs/ présent sur le dépôt public" >&2
  exit 1
fi

files=()
for f in \
  "$ROOT/.github/workflows/shorebird-patch.yml" \
  "$ROOT/.github/workflows/store-release.yml"; do
  if [ ! -f "$f" ]; then
    echo "FAIL: workflow manquant: $f" >&2
    exit 1
  fi
  files+=("$f")
done

python3 - "$ROOT" "${files[@]}" <<'PY'
import base64
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
files = [Path(p) for p in sys.argv[2:]]

try:
    import yaml  # type: ignore
    HAVE_YAML = True
except Exception:
    yaml = None
    HAVE_YAML = False


def rel(path):
    try:
        return str(path.relative_to(root))
    except ValueError:
        return str(path)


def kind_of(path, raw):
    name = path.name
    if "shorebird-patch" in name:
        return "patch"
    if "store-release" in name:
        return "store"
    if "fastlane" in raw or "USE_SHOREBIRD" in raw:
        return "store"
    if "--no-codesign" in raw or "shorebird patch" in raw:
        return "patch"
    return "unknown"


def check_ios_cocoapods(text, errors):
    if "gem install cocoapods --no-document" not in text:
        errors.append("release-ios n'installe pas cocoapods dans le Ruby actif")
    if "pod --version" not in text:
        errors.append("release-ios ne vérifie pas pod --version")
    unset_text = "\n".join(line for line in text.splitlines() if "unset " in line)
    missing = [
        var
        for var in (
            "RUBYOPT",
            "RUBYLIB",
            "GEM_HOME",
            "GEM_PATH",
            "BUNDLE_GEMFILE",
            "BUNDLE_BIN_PATH",
            "BUNDLER_SETUP",
        )
        if var not in unset_text
    ]
    if missing:
        errors.append(
            "release-ios ne nettoie pas l'environnement Bundler pour pod (manquant: "
            + ", ".join(missing)
            + ")"
        )
    if "export GEM_HOME=" not in text:
        errors.append("release-ios ne restaure pas GEM_HOME dans le wrapper pod")
    if "export GEM_PATH=" not in text:
        errors.append("release-ios ne restaure pas GEM_PATH dans le wrapper pod")
    bundle_pod = re.search(r"bundle exec sh -c 'which pod && pod --version'", text)
    if not bundle_pod:
        errors.append("release-ios ne vérifie pas pod --version sous bundle exec avant fastlane")
    else:
        fastlane_pos = text.find("bundle exec fastlane ios")
        if fastlane_pos != -1 and bundle_pod.start() > fastlane_pos:
            errors.append("la vérification pod sous bundle exec doit précéder bundle exec fastlane")


def analyze_with_yaml(path, raw, doc):
    errors = []
    k = kind_of(path, raw)

    if not isinstance(doc, dict):
        return ["YAML racine invalide"]

    def normalize_key(key):
        if key is True:
            return "on"
        return str(key)

    top_keys = {normalize_key(key) for key in doc.keys()}

    # 1. Déclencheur unique workflow_dispatch
    on_block = None
    for key, value in doc.items():
        if normalize_key(key) == "on":
            on_block = value
            break
    if on_block is None:
        errors.append("déclencheur 'on' absent")
    else:
        if isinstance(on_block, dict):
            triggers = {normalize_key(key) for key in on_block.keys()}
        elif isinstance(on_block, str):
            triggers = {on_block}
        elif isinstance(on_block, list):
            triggers = {str(item) for item in on_block}
        else:
            triggers = set()
        if triggers != {"workflow_dispatch"}:
            errors.append(f"déclencheurs autorisés uniquement workflow_dispatch, trouvé: {sorted(triggers)}")
    for forbidden in ("pull_request", "pull_request_target", "push", "schedule", "workflow_call"):
        if forbidden in top_keys:
            errors.append(f"déclencheur interdit présent: {forbidden}")

    # 2. permissions: contents: read au niveau workflow
    perms = doc.get("permissions")
    if not (isinstance(perms, dict) and perms == {"contents": "read"}):
        errors.append(f"permissions doit valoir contents: read, trouvé: {perms!r}")

    # 3. environment sur chaque job utilisant un secret
    jobs = doc.get("jobs")
    if not isinstance(jobs, dict) or not jobs:
        errors.append("aucun job trouvé")
        jobs = {}
    expected_env = "production-patch" if k == "patch" else "production-release" if k == "store" else None
    if expected_env:
        found_env = False
        for job_name, job in jobs.items():
            if not isinstance(job, dict):
                continue
            dumped = yaml.safe_dump(job, sort_keys=True)
            env_value = job.get("environment")
            if isinstance(env_value, dict):
                env_value = env_value.get("name")
            if env_value == expected_env:
                found_env = True
            if "secrets." in dumped and env_value != expected_env:
                errors.append(f"job {job_name} utilise un secret sans environment: {expected_env}")
        if not found_env:
            errors.append(f"environment {expected_env} absent")

    # 4. inputs stricts
    wd = None
    if isinstance(on_block, dict):
        wd = on_block.get("workflow_dispatch")
    if not isinstance(wd, dict) or not isinstance(wd.get("inputs"), dict):
        errors.append("inputs workflow_dispatch absents")
    else:
        inputs = wd["inputs"]
        if k == "patch":
            choice_names = ("app", "platform", "track")
        elif k == "store":
            choice_names = ("app", "platform", "android_track", "ios_track")
        else:
            choice_names = ("app", "platform")
        for name in choice_names:
            cfg = inputs.get(name)
            if not isinstance(cfg, dict):
                errors.append(f"input {name} absent")
            elif cfg.get("type") != "choice":
                errors.append(f"input {name} doit être de type choice")
        app_cfg = inputs.get("app") or {}
        if app_cfg.get("options") and set(app_cfg.get("options")) != {"rider", "driver"}:
            errors.append("options de app invalides")
        platform_cfg = inputs.get("platform") or {}
        if platform_cfg.get("options") and set(platform_cfg.get("options")) != {"android", "ios", "both"}:
            errors.append("options de platform invalides")
        if k == "patch":
            track_cfg = inputs.get("track") or {}
            if set(track_cfg.get("options") or []) != {"stable", "staging"}:
                errors.append("options de track invalides pour patch")
            if "release_version" not in inputs:
                errors.append("input release_version absent")
        if k == "store":
            if "track" in inputs:
                errors.append("input track ne doit plus exister dans store-release")
            android_track_cfg = inputs.get("android_track") or {}
            if set(android_track_cfg.get("options") or []) != {"internal", "alpha", "production"}:
                errors.append("options de android_track invalides pour store")
            ios_track_cfg = inputs.get("ios_track") or {}
            if set(ios_track_cfg.get("options") or []) != {"beta", "release"}:
                errors.append("options de ios_track invalides pour store")

    # 4b. validation regex de ref dans le job validate
    validate_job = jobs.get("validate")
    if not isinstance(validate_job, dict):
        errors.append("job validate absent")
    else:
        validate_runs = []
        for step in validate_job.get("steps") or []:
            if isinstance(step, dict) and isinstance(step.get("run"), str):
                validate_runs.append(step["run"])
        validate_text = "\n".join(validate_runs)
        if "A-Za-z0-9._/+-" not in validate_text or ".." not in validate_text:
            errors.append("validation regex de ref absente du job validate")
        if k == "store" and validate_text.count("internal|alpha|production") < 2:
            errors.append("validate n'accepte pas production pour android_track (android et both)")

    # 4c/5/6/7/8. Parcours des steps
    checkout_count = 0
    for job_name, job in jobs.items():
        if not isinstance(job, dict):
            continue
        steps = job.get("steps")
        if not isinstance(steps, list):
            errors.append(f"job {job_name} sans steps")
            continue
        has_cleanup = False
        for step in steps:
            if not isinstance(step, dict):
                continue
            if isinstance(step.get("if"), str) and "always()" in step.get("if"):
                has_cleanup = True
            run_text = step.get("run")
            if isinstance(run_text, str):
                if re.search(r"\$\{\{\s*inputs\.", run_text) or re.search(r"\$\{\{\s*github\.event\.inputs\.", run_text):
                    errors.append(f"interpolation directe d'input dans run (job {job_name})")
                if re.search(r"(?m)^\s*set\s+-[A-Za-z]*x[A-Za-z]*\b", run_text):
                    errors.append(f"set -x interdit (job {job_name})")
                if re.search(r"\bprintenv\b", run_text):
                    errors.append(f"printenv interdit (job {job_name})")
            uses = step.get("uses")
            if isinstance(uses, str) and uses.startswith("actions/checkout@"):
                checkout_count += 1
                with_block = step.get("with") or {}
                pc = with_block.get("persist-credentials") if isinstance(with_block, dict) else None
                if str(pc).lower() != "false":
                    errors.append(f"checkout sans persist-credentials: false (job {job_name})")
        if not has_cleanup:
            errors.append(f"étape de nettoyage if: always() absente du job {job_name}")
    if checkout_count == 0:
        errors.append("aucun checkout actions/checkout trouvé")

    # 6. Absence de set -x / printenv dans tout le fichier
    if re.search(r"\bprintenv\b", raw):
        errors.append("printenv présent dans le fichier")
    if re.search(r"(?m)^\s*set\s+-[A-Za-z]*x[A-Za-z]*\b", raw):
        errors.append("set -x présent dans le fichier")

    # 8. Actions tierces autorisées
    for match in re.finditer(r"(?m)^\s*uses:\s*([^#\s]+)", raw):
        action = match.group(1).rstrip()
        if action.startswith("./"):
            continue
        allowed = (
            action.startswith("actions/checkout@")
            or action.startswith("shorebirdtech/setup-shorebird@")
            or action.startswith("ruby/setup-ruby@")
        )
        if not allowed:
            errors.append(f"action non autorisée: {action}")

    # Spécifique patch
    if k == "patch":
        if "--no-codesign" not in raw:
            errors.append("--no-codesign absent du patch iOS")
        if "--platforms=ios" not in raw:
            errors.append("--platforms=ios absent du patch iOS")
        if "--platforms=android" not in raw:
            errors.append("--platforms=android absent du patch Android")
        ios_job = jobs.get("patch-ios")
        if not isinstance(ios_job, dict):
            errors.append("job patch-ios absent")
        else:
            ios_parts = []
            for step in ios_job.get("steps") or []:
                if not isinstance(step, dict):
                    continue
                if isinstance(step.get("run"), str):
                    ios_parts.append(step["run"])
                if isinstance(step.get("env"), dict):
                    ios_parts.extend(f"{key}={value}" for key, value in step["env"].items())
            ios_text = "\n".join(ios_parts)
            if "ALLOW_DIFFS" not in ios_text:
                errors.append("ALLOW_DIFFS absent du job patch-ios")
            if "--allow-native-diffs --allow-asset-diffs" not in ios_text:
                errors.append("--allow-native-diffs --allow-asset-diffs absent du job patch-ios")

    # Spécifique store
    if k == "store":
        if "USE_SHOREBIRD" not in raw:
            errors.append("USE_SHOREBIRD absent de store-release")
        if "bundle exec fastlane android" not in raw or "bundle exec fastlane ios" not in raw:
            errors.append("commandes fastlane android/ios absentes")
        if "requires two different tracks" in raw:
            errors.append("platform=both encore rejeté dans store-release")
        for name in ("android_track", "ios_track"):
            if not re.search(r"(?m)^\s+" + name + r":", raw):
                errors.append(f"input {name} absent de store-release")
        ios_job = jobs.get("release-ios")
        if not isinstance(ios_job, dict):
            errors.append("job release-ios absent")
        else:
            ios_runs = []
            for step in ios_job.get("steps") or []:
                if isinstance(step, dict) and isinstance(step.get("run"), str):
                    ios_runs.append(step["run"])
            check_ios_cocoapods("\n".join(ios_runs), errors)

    if "3.44.9" in raw:
        errors.append("épinglement Flutter 3.44.9 présent")
    if "SHOREBIRD_FLUTTER_VERSION" in raw:
        errors.append("SHOREBIRD_FLUTTER_VERSION présent")

    if "3.50.1" in raw:
        errors.append("version interdite 3.50.1 présente")
    if "--flavor" in raw:
        errors.append("option interdite --flavor présente")

    # Anti-régression: double en-tête Authorization (Fastlane match)
    for job_name, job in jobs.items():
        if not isinstance(job, dict):
            continue
        job_dump = yaml.safe_dump(job, sort_keys=True)
        if "MATCH_GIT_BASIC_AUTHORIZATION" in job_dump and "GIT_CONFIG_KEY_0" in job_dump and "extraheader" in job_dump:
            errors.append(
                f"double en-tête Authorization: MATCH_GIT_BASIC_AUTHORIZATION et GIT_CONFIG_KEY_0 extraheader exportés dans le job {job_name}"
            )

    return errors


def extract_run_blocks(raw):
    lines = raw.splitlines()
    blocks = []
    i = 0
    while i < len(lines):
        m = re.match(r"^(\s*)(?:-\s+)?run:\s*(.*)$", lines[i])
        if not m:
            i += 1
            continue
        indent = len(m.group(1))
        rest = m.group(2).strip()
        if rest and rest not in ("|", ">", "|-", ">-"):
            blocks.append(rest)
            i += 1
            continue
        i += 1
        block = []
        while i < len(lines):
            line = lines[i]
            if line.strip() == "":
                block.append("")
                i += 1
                continue
            current_indent = len(line) - len(line.lstrip(" "))
            if current_indent <= indent:
                break
            block.append(line)
            i += 1
        blocks.append("\n".join(block))
    return blocks


def analyze_text(path, raw):
    errors = []
    k = kind_of(path, raw)

    if not re.search(r"(?m)^on:\s*$", raw):
        errors.append("déclencheur 'on' absent")
    if not re.search(r"(?m)^\s+workflow_dispatch:\s*$", raw):
        errors.append("workflow_dispatch absent")
    for forbidden in ("pull_request", "pull_request_target", "push", "schedule", "workflow_call"):
        if re.search(r"(?m)^\s*" + forbidden + r"\s*:", raw):
            errors.append(f"déclencheur interdit présent: {forbidden}")

    if not re.search(r"(?m)^permissions:\s*$\n\s+contents:\s*read\s*$", raw):
        errors.append("permissions doit valoir contents: read")
    expected_env = "production-patch" if k == "patch" else "production-release" if k == "store" else None
    if expected_env and not re.search(r"(?m)^\s+environment:\s*" + re.escape(expected_env) + r"\s*$", raw):
        errors.append(f"environment {expected_env} absent")

    if k == "patch":
        choice_names = ("app", "platform", "track")
    elif k == "store":
        choice_names = ("app", "platform", "android_track", "ios_track")
    else:
        choice_names = ("app", "platform")
    for name in choice_names:
        pattern = r"(?ms)^      " + name + r":\n(?:(?!^      \S).)*?^\s+type:\s*choice\s*$"
        if not re.search(pattern, raw):
            errors.append(f"input {name} doit être de type choice")
    if "A-Za-z0-9._/+-" not in raw or ".." not in raw:
        errors.append("validation regex de ref absente")
    if k == "store":
        if re.search(r"(?m)^      track:\s*$", raw):
            errors.append("input track ne doit plus exister dans store-release")
        if "requires two different tracks" in raw:
            errors.append("platform=both encore rejeté dans store-release")
        for platform_opt in ("android", "ios", "both"):
            if not re.search(r"(?m)^          - " + platform_opt + r"\s*$", raw):
                errors.append(f"option de platform {platform_opt} absente")
        android_block = re.search(r"(?ms)^      android_track:\n(.*?)(?=^      \S|\Z)", raw)
        android_opts = set(re.findall(r"(?m)^          - (\S+)\s*$", android_block.group(1))) if android_block else set()
        if android_opts != {"internal", "alpha", "production"}:
            errors.append("options de android_track invalides pour store")
        if k == "store" and raw.count("internal|alpha|production") < 2:
            errors.append("validate n'accepte pas production pour android_track (android et both)")

    for block in extract_run_blocks(raw):
        if re.search(r"\$\{\{\s*inputs\.", block) or re.search(r"\$\{\{\s*github\.event\.inputs\.", block):
            errors.append("interpolation directe d'input dans run")
        if re.search(r"(?m)^\s*set\s+-[A-Za-z]*x[A-Za-z]*\b", block):
            errors.append("set -x interdit")
        if re.search(r"\bprintenv\b", block):
            errors.append("printenv interdit")

    checkouts = len(re.findall(r"(?m)^\s*uses:\s*actions/checkout@", raw))
    persist_false = len(re.findall(r"(?m)^\s+persist-credentials:\s*false\s*$", raw))
    if checkouts == 0:
        errors.append("aucun checkout actions/checkout trouvé")
    elif persist_false < checkouts:
        errors.append("checkout sans persist-credentials: false")

    if not re.search(r"(?m)^\s+if:\s*always\(\)", raw):
        errors.append("étape de nettoyage if: always() absente")

    if k == "patch":
        if "--no-codesign" not in raw:
            errors.append("--no-codesign absent du patch iOS")
        if "--platforms=ios" not in raw:
            errors.append("--platforms=ios absent du patch iOS")
        if "--platforms=android" not in raw:
            errors.append("--platforms=android absent du patch Android")
        m = re.search(r"(?ms)^  patch-ios:\n(.*?)(?=^  \S|\Z)", raw)
        if not m:
            errors.append("job patch-ios absent")
        else:
            ios_block = m.group(1)
            if "ALLOW_DIFFS" not in ios_block:
                errors.append("ALLOW_DIFFS absent du job patch-ios")
            if "--allow-native-diffs --allow-asset-diffs" not in ios_block:
                errors.append("--allow-native-diffs --allow-asset-diffs absent du job patch-ios")
    if k == "store":
        if "USE_SHOREBIRD" not in raw:
            errors.append("USE_SHOREBIRD absent de store-release")
        if "bundle exec fastlane android" not in raw or "bundle exec fastlane ios" not in raw:
            errors.append("commandes fastlane android/ios absentes")
        m = re.search(r"(?ms)^  release-ios:\n(.*?)(?=^  \S|\Z)", raw)
        if not m:
            errors.append("job release-ios absent")
        else:
            check_ios_cocoapods(m.group(1), errors)

    if "3.44.9" in raw:
        errors.append("épinglement Flutter 3.44.9 présent")
    if "SHOREBIRD_FLUTTER_VERSION" in raw:
        errors.append("SHOREBIRD_FLUTTER_VERSION présent")

    if "3.50.1" in raw:
        errors.append("version interdite 3.50.1 présente")
    if "--flavor" in raw:
        errors.append("option interdite --flavor présente")

    # Anti-régression: double en-tête Authorization (Fastlane match)
    jobs_match = re.search(r"(?ms)^jobs:\n(.*)", raw)
    job_blocks = re.split(r"(?m)^  [A-Za-z0-9_-]+:\s*$", jobs_match.group(1)) if jobs_match else [raw]
    for job_block in job_blocks:
        if "MATCH_GIT_BASIC_AUTHORIZATION" in job_block and "GIT_CONFIG_KEY_0" in job_block and "extraheader" in job_block:
            errors.append("double en-tête Authorization: MATCH_GIT_BASIC_AUTHORIZATION et GIT_CONFIG_KEY_0 extraheader exportés dans le même job")

    return errors


total_errors = 0
for path in files:
    raw = path.read_text(encoding="utf-8")
    if HAVE_YAML:
        try:
            doc = yaml.safe_load(raw)
            errors = analyze_with_yaml(path, raw, doc)
        except Exception as exc:
            errors = [f"YAML invalide: {exc}"]
    else:
        errors = analyze_text(path, raw)

    if errors:
        total_errors += len(errors)
        print(f"FAIL {rel(path)}")
        for err in errors:
            print(f"  - {err}")
    else:
        print(f"OK   {rel(path)}")

if total_errors:
    print(f"FAILED: {total_errors} règle(s) en échec")
    sys.exit(1)
print(f"OK: {len(files)} workflow(s) conformes (PyYAML={HAVE_YAML})")
PY

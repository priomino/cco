#!/bin/bash
# inspect-unsloth-load.sh - runs inside the engine image (no engine started): Unsloth's load request schema and extra-argument handling.
SITE=$(find "$HOME/.unsloth/studio/unsloth_studio/lib" -maxdepth 3 -type d -name site-packages 2>/dev/null | head -1)
PY="$HOME/.unsloth/studio/unsloth_studio/bin/python"
[ -x "$PY" ] || PY=python3
export SITE
"$PY" - <<'PYEOF'
import ast, os
site = os.environ["SITE"]
def short(s, n=118):
    s = " ".join(str(s).split())
    return s if len(s) <= n else s[:n] + "..."
path = site + "/studio/backend/models/inference.py"
src = open(path, encoding="utf-8").read()
tree = ast.parse(src)
classes = [n for n in tree.body if isinstance(n, ast.ClassDef)]
print("=== classes in models/inference.py (%d): %s" % (len(classes), ", ".join(c.name for c in classes)[:1500]))
printed = 0
for node in classes:
    if "Load" in node.name or "Extra" in node.name or "Llama" in node.name:
        fields = [n for n in node.body if isinstance(n, ast.AnnAssign) and isinstance(n.target, ast.Name)]
        print("class %s (%d fields)" % (node.name, len(fields)))
        for n in fields:
            if printed >= 170:
                break
            ann = ast.get_source_segment(src, n.annotation) or ""
            val = ast.get_source_segment(src, n.value) if n.value is not None else ""
            print("   %s: %s = %s" % (n.target.id, short(ann, 40), short(val, 80)))
            printed += 1
PYEOF
F="$SITE/studio/backend/core/inference/llama_server_args.py"
echo "=== definitions in llama_server_args.py ==="
grep -n -E '^(def |class |[A-Z][A-Z0-9_]+ *[:=])' "$F" | cut -c1-170 | head -70
echo "=== llama_server_args.py lines 655-700 ==="
sed -n '655,700p' "$F" | cut -c1-170
echo "=== where requests name the extras (models/) ==="
grep -rn --include='*.py' -E 'llama_extra_args|extra_args' "$SITE/studio/backend/models" | sed "s#$SITE/##" | cut -c1-200 | head -25
echo "=== load routes ==="
grep -n -E '@router\.(post|get|put)\("[^"]*(load|unload|status)[^"]*"' "$SITE/studio/backend/routes/inference.py" | cut -c1-170 | head
echo "=== how unsloth run loads the model ==="
grep -rn --include='*.py' -E 'api/inference/load|/inference/load|load_model\(' "$SITE/unsloth_cli" "$SITE/studio/backend/run.py" 2>/dev/null | sed "s#$SITE/##" | cut -c1-200 | head -15
echo SCHEMA_SCAN_DONE
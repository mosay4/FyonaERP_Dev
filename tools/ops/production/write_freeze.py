# Read or change this machine's write-freeze state through its own panel.
# usage: write_freeze.py get | write_freeze.py post '<json>'   (environment: the backup agent's env file)
import sys, json
sys.path.insert(0, "/opt/fyona-backup")
import fyona_backup as f
body = json.loads(sys.argv[2]) if sys.argv[1] == "post" else None
code, res = f.panel_freeze(body)
print(code, json.dumps(res, ensure_ascii=False))

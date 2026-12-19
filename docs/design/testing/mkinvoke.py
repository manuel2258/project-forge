import json,pathlib,subprocess,sys
# usage: mk.py project tier[,tier] [extra]... -> prints args json
ROOT=pathlib.Path(__file__).resolve().parents[3]  # the repository root
project=sys.argv[1]; tiers=sys.argv[2].split('+')
files=set()
for t in tiers:
    out=subprocess.run(['grep','-rlE','--include=*_test.exs',r'tier: :%s([^a-z0-9_]|$)'%t,'test'],cwd=ROOT/project,capture_output=True,text=True).stdout.split()
    files|=set(out)
args=[project,'--exclude','test']
for t in tiers: args+=['--include','tier:'+t]
args+=sorted(files)
print(json.dumps({"command":"test","args":args}))

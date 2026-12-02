import os, pathlib, subprocess, tempfile
worktree = pathlib.Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="ezgha-pr-policy-") as folder:
    root=pathlib.Path(folder)
    fake=root/"gh"
    fake.write_text("""#!/usr/bin/env python3
import json,sys,os,re
a=sys.argv[1:]; path=a[3] if a[1:3]==['-X','POST'] else a[1]
def make(i):
 return dict(id=i,status="in_progress",event="pull_request",path=".github/workflows/pr-cleanup.yml" if i==4 else ".github/workflows/ci.yml",created_at="2026-12-01T12:00:00Z",head_sha="a"*40,run_attempt=1,repository={"id":1},pull_requests=[{"number":i,"base":{"repo":{"id":1}},"head":{"repo":{"id":1}}}])
if path=="graphql":
 assert not os.getenv("GH_TOKEN") and not os.getenv("GITHUB_TOKEN")
 i=int(re.search(r"number:(\\d+)",a[-1]).group(1))
 p=dict(number=i,state="MERGED" if i==1 else "OPEN",updatedAt="2030-01-01T00:00:00Z" if i==3 else "2026-12-01T12:00:00Z",headRepository={"databaseId":1})
 print(json.dumps({"data":{"repository":{"databaseId":1,"pullRequest":p}}}));sys.exit()
assert os.getenv("GH_TOKEN")=="fake-app"
if "status=" in path:
 print(json.dumps({"workflow_runs":[make(i) for i in range(1,5)] if "status=in_progress" in path else [],"total_count":4}))
elif path.endswith("/cancel"):
 with open(os.environ["TEST_LOG"],"a") as f: print(path.rsplit("/",2)[1],file=f)
elif "/jobs?" in path:
 print(json.dumps({"total_count":0}))
else:
 print(json.dumps(make(int(path.rsplit("/",1)[-1]))))
""")
    fake.chmod(0o755)
    log=root/"actions"
    env=dict(os.environ, PATH=folder+":"+os.environ["PATH"], GH_TOKEN="fake-app",GITHUB_TOKEN="fake-user-env",
             TEST_LOG=str(log),QUEUE_REPOS="org/repo",CANCEL_VERIFY_WAIT_S="0")
    cmd=["bash",str(worktree/"scripts/trim-queued-runs.sh"),"--pr-lifecycle","--min-pr-age-hours","1"]
    out=subprocess.run([*cmd,"--dry-run"],env=env,text=True,capture_output=True)
    assert "candidates_identified: 2" in out.stdout and not log.exists(),out
    out=subprocess.run([*cmd,"--apply"],env=env,text=True,capture_output=True)
    assert out.returncode==0,out.stdout + out.stderr
    assert log.read_text().splitlines()==["1","2"],out
    print("PASS: active merged and inactive current-head runs cancelled; recent and preview cleanup kept; dry-run read only; App and user auth separated")

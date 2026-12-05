"""Create the offline installer payload from committed, allow-listed resources and pinned inputs.

This is a developer build tool. Run build-launcher, build-native-core, prepare-embedded-python
and prepare-tunnel-dependencies first. No application process is started.
"""
import argparse
import hashlib
import io
import json
import re
import subprocess
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests" / "standalone"))
from package_inventory import REQUIRED_INPUTS, inspect_candidate, safe_relative

digest = lambda data: hashlib.sha256(data).hexdigest()
def read_json(p):
    return json.loads(Path(p).read_text(encoding="utf-8-sig"))
def git(path, *args):
    return subprocess.check_output(["git", "--no-optional-locks", "-C", str(path), *args])
def ensure(value, msg):
    if not value:
        raise ValueError(msg)
def archive_git(repo, revision):
    return git(repo, "archive", "--format=zip", revision)
def require_hash(data, expected, what):
    ensure(isinstance(expected,str) and digest(data) == expected.lower(), "Unverified input: " + what)
    return data

def build(args):
    dest=args.out.resolve()
    ensure(not dest.exists(), "Output directory must be new")
    subprocess.run([sys.executable, "-I", "-B", str(ROOT/"tests/standalone/check_release_annotations.py")],check=True)
    ensure(not git(ROOT, "status", "--porcelain", "--untracked-files=no").strip(), "Commit tracked changes before staging")
    head=git(ROOT, "rev-parse", "HEAD").decode().strip()
    inputs = args.inputs.resolve()
    core = args.core_build.resolve()
    build_info = read_json(core/"build-receipt.json")
    revision = build_info["upstream_revision"]
    ensure(not build_info["baseline"] and re.fullmatch("[a-f0-9]{40}",revision),"Expected patched, pinned native source")
    require_hash((ROOT/"native/optional-skills.patch").read_bytes(),build_info["patch_sha256"],"native patch")
    payload={}; owners={}; components=[]; originals={}
    def add(owner,path,data):
        ensure(safe_relative(path) and path not in payload and data, "Invalid, empty or duplicate file: " + path)
        payload[path]=data
        owners.setdefault(owner,[]).append(path)
    def source(owner,version,url,rev,blob,leaf,license_id,license_path):
        ensure(safe_relative(leaf),"Invalid source path")
        p="originals/"+leaf
        ensure(p not in originals,"Duplicate source " + p)
        originals[p]=blob
        components.append(dict(id=owner,version=version,source=dict(url=url,revision=rev,archive=p,sha256=digest(blob)),license=dict(spdx=license_id,path=license_path),files=owners[owner]))
    app_src=archive_git(ROOT,head)
    with zipfile.ZipFile(io.BytesIO(app_src)) as src:
        wanted={p for p in REQUIRED_INPUTS if "/" not in p and p!="RelayStudio.exe"}
        for p in src.namelist():
            if p.endswith("/"): continue
            if p in wanted or p.startswith(("ui/","browser-bridge/","builtin-skills/")):
                add("application",p,src.read(p))
    add("application","RelayStudio.exe",(ROOT/"RelayStudio.exe").read_bytes())
    add("application","third-party/preact-LICENSE.txt",(ROOT/"ui-src/node_modules/preact/LICENSE").read_bytes())
    source("application",args.version,"https://github.com/yuan88964/RelayStudio/archive/"+head+".zip",head,app_src,"RelayStudio-"+head+".zip","MIT","LICENSE")
    # Stage the official embedded interpreter byte-for-byte; do not enable site or modify its path file.
    lock=read_json(ROOT/"scripts/python-runtime.lock.json"); name=lock["source"].split("/")[-1]
    blob=require_hash((inputs/name).read_bytes(),lock["sha256"],name)
    with zipfile.ZipFile(io.BytesIO(blob)) as z:
        for e in z.namelist():
            ensure(safe_relative(e) and "/" not in e, "Unexpected Python archive shape")
            data=z.read(e)
            require_hash((ROOT/"bin/python"/e).read_bytes(),digest(data),e)
            add("python","bin/python/"+e,data)
    source("python",lock["version"],lock["source"],lock["version"],blob,name,"PSF-2.0","bin/python/LICENSE.txt")
    lock=read_json(ROOT/"scripts/webview2-sdk.lock.json"); name=lock["source"].split("/")[-1]
    blob=require_hash((inputs/name).read_bytes(),lock["sha256"],name)
    with zipfile.ZipFile(io.BytesIO(blob)) as z:
        for item in lock["files"]:
            data=require_hash(z.read(item["entry"]),item["sha256"],item["entry"])
            require_hash((ROOT/"bin/webview2"/item["name"]).read_bytes(),digest(data),item["name"])
            add("webview2","bin/webview2/"+item["name"],data)
    source("webview2",lock["version"],lock["source"],lock["version"],blob,name,"LicenseRef-Microsoft-WebView2","bin/webview2/LICENSE.txt")
    blob=archive_git(args.upstream.resolve(),revision)
    with zipfile.ZipFile(io.BytesIO(blob)) as z:
        add("native-core","third-party/native-core/LICENSE",z.read("LICENSE"))
    add("native-core","bin/relaystudio-core.exe",require_hash((ROOT/"bin/relaystudio-core.exe").read_bytes(),build_info["output_sha256"],"native core"))
    add("native-core","third-party/native-core/build-receipt.json",(core/"build-receipt.json").read_bytes())
    add("native-core","third-party/native-core/protocol-LICENSE",(core/"protocol/LICENSE").read_bytes())
    go=args.go.resolve()
    add("native-core","third-party/native-core/go-LICENSE",(go.parents[1]/"LICENSE").read_bytes())
    linked=subprocess.check_output([str(go),"version","-m",str(ROOT/"bin/relaystudio-core.exe")],encoding="utf-8")
    add("native-core","third-party/native-core/linked-modules.txt",linked.replace(str(ROOT/"bin/relaystudio-core.exe"),"relaystudio-core.exe").encode("utf-8"))
    for line in linked.splitlines():
        fields=line.strip().split()
        if fields[:1]!=["dep"] or len(fields)<4: continue
        mod,tag=fields[1:3]
        escaped=re.sub("[A-Z]",lambda m:"!"+m[0].lower(),mod)
        md=args.mod_cache/(escaped+"@"+tag)
        licenses=sorted(p for p in md.glob("*") if p.is_file() and p.name.lower().startswith(("license","copying","notice")))
        ensure(licenses, "Missing module license: "+mod)
        for p in licenses:
            add("native-core","third-party/native-core/modules/"+mod+"/"+p.name,p.read_bytes())
    source("native-core","0.9.2","https://github.com/uvwt/agentdock/archive/"+revision+".zip",revision,blob,"agentdock-"+revision+".zip","Apache-2.0","third-party/native-core/LICENSE")
    # The vendor manifest is produced after checking the official release archive/asset.
    vendor=read_json(ROOT/"scripts/tunnel-dependencies.lock.json")
    deps=vendor["dependencies"]
    ensure({d["name"] for d in deps}=={"cloudflared","tunnel-client"} and len(deps)==2, "Both approved tunnel components are required")
    assigned=set()
    for item in deps:
        cid=item["name"]; name=item["fileName"]; ensure(safe_relative(name) and "/" not in name, "Invalid source archive name")
        blob=require_hash((inputs/name).read_bytes(), item["sha256"],name)
        dest_exe="bin/"+cid+".exe"
        ensure(item["installPath"]==dest_exe and len(blob)==item["size"], "Vendor asset shape changed")
        data=require_hash((ROOT/dest_exe).read_bytes(),item["binarySha256"],cid)
        if cid=="cloudflared": require_hash(blob,digest(data),cid+" official raw asset")
        else:
            with zipfile.ZipFile(io.BytesIO(blob)) as z: require_hash(z.read(item["archiveEntry"]),digest(data),cid+" official zip member")
        add(cid,dest_exe,data)
        notice_root="third-party/"+cid
        ensure(item["noticeDirectory"]==notice_root,"Invalid notice root")
        for record in vendor["noticeFiles"]:
            n=record["path"]
            if n.startswith(notice_root+"/") or (cid=="cloudflared" and n=="third-party/TUNNEL-NOTICE.md"):
                ensure(safe_relative(n),"Invalid notice path")
                add(cid,n,require_hash(git(ROOT,"show",head+":"+n),record["sha256"],n))
                assigned.add(n)
        version=item["version"].removeprefix("v")
        source(cid,version,item["url"],version,blob,name,item["license"],notice_root+"/LICENSE")
    ensure(len(assigned)==len(vendor["noticeFiles"]),"Unassigned third-party notice")
    dest.mkdir(parents=True,exist_ok=False)
    for p,data in originals.items():
        q=dest/p;q.parent.mkdir(parents=True,exist_ok=True);q.write_bytes(data)
    package=dest/"payload.zip"
    with zipfile.ZipFile(package,"w",compression=zipfile.ZIP_DEFLATED,compresslevel=6) as out:
        for p in sorted(payload):
            info=zipfile.ZipInfo(p,(2000,1,1,0,0,0));info.compress_type=zipfile.ZIP_DEFLATED
            out.writestr(info,payload[p])
    receipt=dict(schema=1,type="zip-payload",artifact=dict(sha256=digest(package.read_bytes())),files=[dict(path=p,size=len(data),sha256=digest(data)) for p,data in sorted(payload.items())],components=components)
    package.with_name("payload.zip.receipt.json").write_text(json.dumps(receipt,indent=2,ensure_ascii=False),encoding="utf-8")
    kind,layers=inspect_candidate(str(package)); failures=[i for row in layers.values() for i in row["blockers"]]
    ensure(not failures,"Payload preflight failed: "+str(failures))
    print(json.dumps(dict(type=kind,files=len(payload),sha256=receipt["artifact"]["sha256"],zip=str(package))))
if __name__=="__main__":
    p=argparse.ArgumentParser(description=__doc__)
    for flag in ("inputs","core-build","upstream","go","mod-cache","out"):
        p.add_argument("--"+flag,type=Path,required=True)
    p.add_argument("--version",required=True)
    build(p.parse_args())

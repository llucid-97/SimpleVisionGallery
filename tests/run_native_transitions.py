# Target audience: agents. Copy maintained fixture inputs into ignored scratch before builds.
from pathlib import Path
import os, plistlib, shutil, subprocess, sys, tempfile
root=Path(__file__).resolve().parents[1]
source=root/'tests/native'
base=root/'.codex-tests/core-runtime'
required=['GALLERY_SIMULATOR_UDID','GALLERY_GENERATED_TEST_BUNDLE','GALLERY_SIMULATOR_TEST_TEAM']
missing=[name for name in required if not os.environ.get(name)]
if missing: raise SystemExit('Set required environment variables: '+', '.join(missing))
if os.environ['GALLERY_GENERATED_TEST_BUNDLE'] in {'com.llucid.simplevisiongallery','meta.xla.simple-vision-tools'}:
 raise SystemExit('Use a dedicated generated-data-only test bundle')
base.mkdir(parents=True,exist_ok=True)
scratch=Path(tempfile.mkdtemp(prefix='run-',dir=base))
(scratch/".delete").touch()
shutil.copytree(source,scratch,dirs_exist_ok=True,ignore=shutil.ignore_patterns('__pycache__','*.pyc'))
print('Evidence workspace: '+str(scratch),flush=True)
team=os.environ['GALLERY_SIMULATOR_TEST_TEAM']; bundle=os.environ['GALLERY_GENERATED_TEST_BUNDLE']
with (scratch/'existing-test.entitlements').open('wb') as f: plistlib.dump({'application-identifier':team+'.'+bundle,'com.apple.developer.team-identifier':team,'get-task-allow':True,'keychain-access-groups':[team+'.'+bundle]},f)
env=os.environ.copy()
for name in ('GALLERY_DIAGNOSTIC_SMALL',):
 env.pop(name,None)
env.update(GALLERY_FIXTURE_SOURCE=str(root), GALLERY_FIXTURE_REVISION=subprocess.check_output(['git','rev-parse','HEAD'],cwd=root,text=True).strip())
print('Scope: generated Photos transitions and retained-prefetch timings',flush=True)
for runner in ['run_existing_photos.py','run_functional.py']:
 print('RUN '+runner,flush=True)
 subprocess.run([sys.executable,str(scratch/runner)],cwd=root,env=env,check=True)
 if runner == 'run_existing_photos.py':
  subprocess.run([sys.executable,str(scratch/'validate_timing.py'),str(scratch/'photos-native-result.json')],check=True)
 snapshot=scratch/'source-snapshot.json'
 if snapshot.exists(): shutil.copy(snapshot,scratch/('source-'+runner+'.json'))

print('RUN viewer menu RPA', flush=True)
subprocess.run([sys.executable, str(root/'tests/run_viewer_rpa.py')], cwd=root, env=env, check=True)

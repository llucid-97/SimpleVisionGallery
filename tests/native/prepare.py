# Target audience: agents. Inject proof hooks only into a task-owned generated-data copy.
from pathlib import Path
import shutil, hashlib, json, subprocess, os, uuid
here=Path(__file__).resolve().parent
root=Path(os.environ.get('GALLERY_FIXTURE_SOURCE',str(here.parents[1]))).resolve()
out=here/'fixture'
if out.exists(): shutil.rmtree(out)  # task-owned derived fixture only
out.mkdir()
shutil.copytree(root/'SimpleVisionGallery',out/'SimpleVisionGallery')
fixture_app=(here/'FixtureApp.swift').read_text()
(out/'SimpleVisionGallery/SimpleVisionGalleryApp.swift').write_text(fixture_app)
timing=(here/'NativeAutoTimings.swift').read_text()
if os.environ.get('GALLERY_DIAGNOSTIC_SMALL') == '1':
    timing=timing.replace('state.seedPhotos(); try await wait("seed_photos", timeout: 120, until: { state.status == "PhotosSeeded-1000" })','state.seedPhotos(20); try await wait("seed_photos", timeout: 120, until: { state.status == "PhotosSeeded-20" })')
(out/'SimpleVisionGallery/NativeAutoTimings.swift').write_text(timing)
project=(here/'project.yml').read_text().replace('com.llucid.nonblocking-delete-measurement','com.llucid.gallery-core-contracts-generated').replace('../measurement.entitlements','../measurement.entitlements')
# The viewer uses the same pinned Swift packages as the production app.
production_project = (root/'project.yml').read_text()
packages = production_project.split('\npackages:\n', 1)[1].split('\ntargets:\n', 1)[0]
project = project.replace('\ntargets:\n', '\npackages:\n'+packages+'\ntargets:\n', 1)
project = project.replace('\nschemes:\n', '\n    dependencies:\n      - package: SharpSceneViewer\n        product: SplatCore\nschemes:\n', 1)
(out/'project.yml').write_text(project)

def replace(path,a,b):
 s=path.read_text(); n=s.count(a)
 if n!=1: raise RuntimeError(f'Expected one anchor in {path.name}, got {n}: {a[:80]}')
 path.write_text(s.replace(a,b,1))

g=out/'SimpleVisionGallery/Gallery'
p=g/'GalleryViewerMedia.swift'
replace(p,'import AVFoundation', 'import AVFoundation\nimport QuartzCore')
replace(p,'    func load(asset: PHAsset, spatialEnabled: Bool) async {', '    func proofHasPrefetched(_ key: String) -> Bool { GallerySceneCache.shared.hasPrefetched(key, owner: prefetchOwnerID) }\n\n    func load(asset: PHAsset, spatialEnabled: Bool) async {')
replace(p,'        let requestedKey = GallerySceneCache.key(for: asset)', '        let requestedKey = GallerySceneCache.key(for: asset)\n        CoreTrace.shared.didEnter(key: requestedKey)')
replace(p,'        cancelCurrent(releaseImage: preparedKey != requestedKey)', '        let proofCancelStarted = CACurrentMediaTime()\n        cancelCurrent(releaseImage: preparedKey != requestedKey)\n        CoreTrace.shared.didCancel(key: requestedKey, started: proofCancelStarted)')
replace(p,'            defer { promoted?.cancel() }', '            defer { promoted?.cancel() }\n            CoreTrace.shared.didStartTask(key: requestedKey)')
if 'private func presentImage(' in p.read_text():
 replace(p,'            let entity = Entity()\n            entity.components.set(component)', '            let proofEntityStarted = CACurrentMediaTime()\n            let entity = Entity()\n            entity.components.set(component)\n            CoreTrace.shared.didSetEntity(key: key, started: proofEntityStarted)')
 replace(p,'                presentImage(ready, key: requestedKey, spatialEnabled: spatialEnabled)', '                CoreTrace.shared.didStartTask(key: requestedKey)\n                presentImage(ready, key: requestedKey, spatialEnabled: spatialEnabled)')
 replace(p,'            self.fallbackImage = image.fallback\n        }\n    }\n\n    fileprivate static func videoAspectRatio', '            self.fallbackImage = image.fallback\n        }\n        CoreTrace.shared.loadEnd(key: key, success: self.imageEntity != nil || self.fallbackImage != nil, owner: ObjectIdentifier(self))\n    }\n\n    fileprivate static func videoAspectRatio')
 replace(p,'                await presentVideo(ready, token: token)', '                CoreTrace.shared.didStartTask(key: requestedKey)\n                await presentVideo(ready, token: token)')
 replace(p,'            self.spatialVideoComponent = component\n        }\n    }', '            self.spatialVideoComponent = component\n        }\n        if let key = self.currentKey { CoreTrace.shared.loadEnd(key: key, success: self.player != nil, owner: ObjectIdentifier(self)) }\n    }')
else:
 replace(p,'                        let entity = Entity()\n                        entity.components.set(component)', '                        let proofEntityStarted = CACurrentMediaTime()\n                        let entity = Entity()\n                        entity.components.set(component)\n                        CoreTrace.shared.didSetEntity(key: requestedKey, started: proofEntityStarted)')
replace(p,'        let promoted = prefetchKey == requestedKey ? prefetchTask : nil', '        let promoted = prefetchKey == requestedKey ? prefetchTask : nil\n        CoreTrace.shared.loadStart(key: requestedKey, mode: warmed != nil ? "retained" : (promoted != nil ? "promoted" : "foreground"))')
replace(p,'            if self.generation == token {\n                self.isLoading = false','            if self.generation == token {\n                CoreTrace.shared.loadEnd(key: requestedKey, success: self.imageEntity != nil || self.fallbackImage != nil || self.player != nil, owner: ObjectIdentifier(self))\n                self.isLoading = false')
replace(p,'                        self.prefetched.insert(key)\n','                        self.prefetched.insert(key)\n                        CoreTrace.shared.didPrefetch(key: key)\n')
p=g/'GalleryViewerView.swift'
needle='.accessibilityIdentifier("gallery-viewer-media")'
replace(p,needle,needle+'\n                    .onAppear { CoreTrace.shared.register(session: session.id, media: media) }\n                    .onDisappear { CoreTrace.shared.unregister(session: session.id) }\n                    .onChange(of: media.imageEntity != nil || media.fallbackImage != nil, initial: true) { _, ready in\n                        if ready { NativeAutoTimings.shared.readySessions.insert(session.id) }\n                    }')
# Generated test app may safely use a dedicated scene namespace.
p=g/'GalleryViewerWindows.swift';s=p.read_text().replace('"gallery-viewer"','"core-contract-viewer-v1"').replace('"gallery-viewer-pair"','"core-contract-pair-v1"');p.write_text(s)
files=sorted((root/'SimpleVisionGallery').rglob('*.swift'))
record={str(f.relative_to(root)):hashlib.sha256(f.read_bytes()).hexdigest() for f in files}
(here/'source-snapshot.json').write_text(json.dumps(dict(head=os.environ.get('GALLERY_FIXTURE_REVISION') or subprocess.check_output(['git','rev-parse','HEAD'],cwd=root,text=True).strip(),sha256=record),indent=2)+'\n')
print('Prepared fresh-source fixture:',len(files),'Swift files')

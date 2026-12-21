# Target audience: developers. Production shared-media behavior with generated fixtures.
from pathlib import Path
import subprocess,sys,tempfile
root=Path(sys.argv[1]) if len(sys.argv)>1 else Path.cwd();s=(root/'SimpleVisionGallery/Gallery/GalleryViewerMedia.swift').read_text()
def block(marker):
 start=s.index(marker);b=s.index('{',start);depth=0
 for i in range(b,len(s)):
  if s[i]=='{':depth+=1
  elif s[i]=='}':
   depth-=1
   if depth==0:return s[start:i+1]
 raise ValueError(marker)
methods='\n'.join(block(m) for m in ['    func preparedImage(for asset:', '    func preparedVideo(for asset:', '    private func rememberVideo(', '    private func clearSources(', '    private func clearPhotos()'])
code='''
import Foundation
struct GalleryMediaItem {let localIdentifier:String;let photosAsset:Bool?
 static func sourceIdentifier(forCacheKey key:String)->String? {
  var value=key
  for suffix in [":scene",":original",":video"] where value.hasSuffix(suffix) { value.removeLast(suffix.count);break }
  guard let separator=value.lastIndex(of:":") else {return nil}
  return String(value[..<separator])
 }
}
struct GalleryPreparedImage {let marker:String}
@MainActor final class GalleryPreparedVideo {var isForeground=false;func promote(){isForeground=true}}
enum GalleryPrefetchedMedia {case video(GalleryPreparedVideo)}
enum GalleryViewerPreferences {static let globalPrefetchItemBudget=20}
final class FakeTask {func cancel(){}}
@MainActor final class Probe {
 struct Entry {var image:GalleryPreparedImage;var access:UInt64}
 struct Pending {var task=FakeTask()}
 struct Retained {var media:GalleryPrefetchedMedia;var owners:Set<UUID>;var access:UInt64}
 final class WeakVideo {weak var video:GalleryPreparedVideo?;var access:UInt64;init(_ v:GalleryPreparedVideo,access:UInt64){video=v;self.access=access}}
 var entries:[String:Entry]=[:],pending:[String:Pending]=[:],pendingVideos:[String:Pending]=[:]
 var completedVideos:[String:WeakVideo]=[:],retainedPrefetch:[String:Retained]=[:]
 var demands:[UUID:[String]]=[:],hiddenSourceGenerations:[String:UUID]=[:]
 var isPrefetchPausedForSharp=false
 var clock:UInt64=0,photosGeneration=UUID()
 var videoPrerollReservation:(key:String,id:UUID)?
 static func key(for asset:GalleryMediaItem)->String {asset.localIdentifier}
 func removeDemandKeys(where predicate:(String)->Bool){}
 func clearSpeculativeVideoPreroll(){videoPrerollReservation=nil}
 METHODS
 func run() {
  let photo=GalleryMediaItem(localIdentifier:"photo",photosAsset:true),file=GalleryMediaItem(localIdentifier:"file:1",photosAsset:nil)
  entries["photo:scene"]=Entry(image:GalleryPreparedImage(marker:"scene"),access:0)
  precondition(preparedImage(for:photo,spatial:false)?.marker=="scene" && entries["photo:scene"]!.access>0)
  isPrefetchPausedForSharp=true
  precondition(preparedImage(for:photo,spatial:false)==nil,"SHARP Original must never borrow a native scene")
  isPrefetchPausedForSharp=false
  let owner=UUID();var held:GalleryPreparedVideo?=GalleryPreparedVideo(); weak var weakHeld=held
  rememberVideo(held!,key:"file:1")
  retainedPrefetch["file:1"]=Retained(media:.video(held!),owners:[owner],access:0)
  precondition(preparedVideo(for:file,foreground:true) === held && held!.isForeground && retainedPrefetch["file:1"] != nil)
  held=nil
  precondition(weakHeld != nil,"retained filesystem video should remain alive")
  retainedPrefetch.removeValue(forKey:"file:1")
  precondition(weakHeld == nil && preparedVideo(for:file,foreground:true)==nil,"weak entry must not extend video lifetime")
  var photos:[GalleryPreparedVideo]=[]
  for i in 0..<21 {let v=GalleryPreparedVideo();photos.append(v);rememberVideo(v,key:"photo\\(i)")}
  precondition(completedVideos.count==20 && completedVideos["photo0"]==nil,"weak entries bounded and oldest pruned")
  let keep=GalleryPreparedVideo(),remove=GalleryPreparedVideo()
  rememberVideo(keep,key:"other:1");rememberVideo(remove,key:"photo:1")
  clearSources(["photo"])
  precondition(completedVideos["photo:1"]==nil && completedVideos["other:1"] != nil,"hiding one Photos source must only purge its cache")
  clearPhotos();precondition(completedVideos.isEmpty && entries["photo:scene"]==nil)
  print("PASS: shared image cache, filesystem video retention, weak video reuse, 20-key limit and Photos access revoke")
 }
}
@main struct Main {@MainActor static func main(){Probe().run()}}
'''.replace(' METHODS',methods)
with tempfile.TemporaryDirectory() as t:
 p=Path(t);(p/'test.swift').write_text(code)
 subprocess.run(['swiftc','-swift-version','5','-parse-as-library',str(p/'test.swift'),'-o',str(p/'test')],check=True)
 subprocess.run([str(p/'test')],check=True)

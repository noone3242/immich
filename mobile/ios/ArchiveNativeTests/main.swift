import Foundation
import Photos

var failures: [String] = []
var checks = 0

func expect<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
  checks += 1
  if actual != expected {
    failures.append("\(label): expected \(expected), got \(actual)")
  }
}

struct FakeResource {
  let kind: String
}

func selectionCode(_ result: ArchiveNativeLogic.SelectionResult<FakeResource>) -> String {
  switch result {
  case .selected(let resource): return "selected:\(resource.kind)"
  case .failure(let code): return code
  }
}

let kinds: [(PHAssetResourceType, String)] = [
  (.photo, "photo"),
  (.video, "video"),
  (.audio, "audio"),
  (.alternatePhoto, "alternatePhoto"),
  (.fullSizePhoto, "fullSizePhoto"),
  (.fullSizeVideo, "fullSizeVideo"),
  (.adjustmentData, "adjustmentData"),
  (.adjustmentBasePhoto, "adjustmentBasePhoto"),
  (.pairedVideo, "pairedVideo"),
  (.fullSizePairedVideo, "fullSizePairedVideo"),
  (.adjustmentBasePairedVideo, "adjustmentBasePairedVideo"),
  (.adjustmentBaseVideo, "adjustmentBaseVideo"),
]
for (type, name) in kinds {
  expect(ArchiveNativeLogic.kindName(type), name, "kindName(\(type.rawValue))")
}
if let unknownType = PHAssetResourceType(rawValue: 4242) {
  expect(ArchiveNativeLogic.kindName(unknownType), "unknown:4242", "kindName(unknown)")
}

expect(ArchiveNativeLogic.authorizationName(.authorized), "authorized", "authorizationName(authorized)")
expect(ArchiveNativeLogic.authorizationName(.limited), "limited", "authorizationName(limited)")
expect(ArchiveNativeLogic.authorizationName(.denied), "denied", "authorizationName(denied)")

let kindOf: (FakeResource) -> String = { $0.kind }
expect(
  selectionCode(ArchiveNativeLogic.selectSingle([FakeResource(kind: "photo")], kind: "photo", kindOf: kindOf)),
  "selected:photo",
  "selectSingle(one)"
)
expect(
  selectionCode(ArchiveNativeLogic.selectSingle(
    [FakeResource(kind: "photo"), FakeResource(kind: "photo")], kind: "photo", kindOf: kindOf)),
  ArchiveNativeErrorCode.ambiguousResource,
  "selectSingle(photo x2)"
)
expect(
  selectionCode(ArchiveNativeLogic.selectSingle(
    [FakeResource(kind: "photo"), FakeResource(kind: "pairedVideo"), FakeResource(kind: "pairedVideo")],
    kind: "pairedVideo",
    kindOf: kindOf)),
  ArchiveNativeErrorCode.ambiguousResource,
  "selectSingle(pairedVideo x2)"
)
expect(
  selectionCode(ArchiveNativeLogic.selectSingle(
    [FakeResource(kind: "video"), FakeResource(kind: "video")], kind: "video", kindOf: kindOf)),
  ArchiveNativeErrorCode.ambiguousResource,
  "selectSingle(video x2)"
)
expect(
  selectionCode(ArchiveNativeLogic.selectSingle([FakeResource(kind: "video")], kind: "photo", kindOf: kindOf)),
  ArchiveNativeErrorCode.resourceNotFound,
  "selectSingle(missing)"
)

expect(
  ArchiveNativeLogic.orderedPresent(requested: ["a", "b", "a", "c"], found: ["a", "c"]),
  ["a", "c"],
  "orderedPresent"
)
expect(
  ArchiveNativeLogic.deleteOutcome(presentBefore: ["a", "b", "c"], stillPresentAfter: ["b"]),
  ArchiveNativeLogic.DeleteOutcome(presentBefore: ["a", "b", "c"], absentAfter: ["a", "c"]),
  "deleteOutcome(partial)"
)
expect(
  ArchiveNativeLogic.deleteOutcome(presentBefore: [], stillPresentAfter: []),
  ArchiveNativeLogic.DeleteOutcome(presentBefore: [], absentAfter: []),
  "deleteOutcome(nothing present)"
)

let sharedStorage = URLSessionConfiguration.ephemeral.httpCookieStorage!
let authCookie = HTTPCookie(properties: [
  .name: "immich_access_token",
  .value: "old-account",
  .domain: "nas.local",
  .path: "/",
])!
let config = ArchiveNativeLogic.uncachedConfiguration(
  headers: ["X-Custom": "1"],
  cookieSnapshot: [authCookie],
  userAgent: "immich-ios/test"
)
expect(config.urlCache == nil, true, "uncachedConfiguration.urlCache is nil")
expect(
  config.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData,
  true,
  "uncachedConfiguration.requestCachePolicy ignores caches"
)
expect(config.httpCookieStorage != nil, true, "uncachedConfiguration has its own cookie storage")
expect(config.httpCookieStorage === sharedStorage, false, "uncachedConfiguration does not share the mutable app cookie storage")
expect(config.httpCookieStorage === HTTPCookieStorage.shared, false, "uncachedConfiguration does not use the process cookie storage")
let nasURL = URL(string: "https://nas.local/api")!
expect(
  config.httpCookieStorage?.cookies(for: nasURL)?.first?.value,
  "old-account",
  "uncachedConfiguration carries the credentials captured at creation"
)
sharedStorage.setCookie(HTTPCookie(properties: [
  .name: "immich_access_token",
  .value: "new-account",
  .domain: "nas.local",
  .path: "/",
])!)
expect(
  config.httpCookieStorage?.cookies(for: nasURL)?.first?.value,
  "old-account",
  "a later login does not change the credentials of an existing archive session"
)
expect(config.httpAdditionalHeaders?["X-Custom"] as? String, "1", "uncachedConfiguration keeps custom headers")
expect(config.httpAdditionalHeaders?["User-Agent"] as? String, "immich-ios/test", "uncachedConfiguration sets user agent")
expect(
  ArchiveNativeLogic.changedSinceExpected(
    requested: ["a", "b", "c", "gone"],
    currentModificationMs: ["a": 10, "b": 20, "c": -1],
    expectedModificationMs: ["a": 10, "b": 19, "c": -1, "gone": 5]
  ),
  ["b"],
  "changedSinceExpected reports only assets edited after the expected modification"
)
expect(
  ArchiveNativeLogic.changedSinceExpected(
    requested: ["a"],
    currentModificationMs: ["a": 10],
    expectedModificationMs: [:]
  ),
  ["a"],
  "changedSinceExpected treats a missing expectation as changed"
)

if failures.isEmpty {
  print("ArchiveNativeLogicTests: \(checks) checks passed")
  exit(0)
}
for failure in failures {
  print("FAIL \(failure)")
}
print("ArchiveNativeLogicTests: \(failures.count) of \(checks) checks failed")
exit(1)

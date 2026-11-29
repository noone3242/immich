import Foundation
import Photos

enum ArchiveNativeErrorCode {
  static let notFound = "NOT_FOUND"
  static let resourceNotFound = "RESOURCE_NOT_FOUND"
  static let ambiguousResource = "AMBIGUOUS_RESOURCE"
  static let cancelled = "HASH_CANCELLED"
  static let readFailed = "READ_FAILED"
  static let noFullAccess = "NO_FULL_ACCESS"
  static let nothingPresent = "NOTHING_PRESENT"
  static let deleteFailed = "DELETE_FAILED"
  static let userCancelled = "USER_CANCELLED"
}

enum ArchiveNativeLogic {
  static func kindName(_ type: PHAssetResourceType) -> String {
    switch type {
    case .photo: return "photo"
    case .video: return "video"
    case .audio: return "audio"
    case .alternatePhoto: return "alternatePhoto"
    case .fullSizePhoto: return "fullSizePhoto"
    case .fullSizeVideo: return "fullSizeVideo"
    case .adjustmentData: return "adjustmentData"
    case .adjustmentBasePhoto: return "adjustmentBasePhoto"
    case .pairedVideo: return "pairedVideo"
    case .fullSizePairedVideo: return "fullSizePairedVideo"
    case .adjustmentBasePairedVideo: return "adjustmentBasePairedVideo"
    case .adjustmentBaseVideo: return "adjustmentBaseVideo"
    default: return "unknown:\(type.rawValue)"
    }
  }

  static func authorizationName(_ status: PHAuthorizationStatus) -> String {
    switch status {
    case .authorized: return "authorized"
    case .limited: return "limited"
    case .denied: return "denied"
    case .restricted: return "restricted"
    case .notDetermined: return "notDetermined"
    @unknown default: return "unknown"
    }
  }

  enum SelectionResult<T> {
    case selected(T)
    case failure(code: String)
  }

  static func selectSingle<T>(_ items: [T], kind: String, kindOf: (T) -> String) -> SelectionResult<T> {
    let matches = items.filter { kindOf($0) == kind }
    if matches.count > 1 {
      return .failure(code: ArchiveNativeErrorCode.ambiguousResource)
    }
    guard let match = matches.first else {
      return .failure(code: ArchiveNativeErrorCode.resourceNotFound)
    }
    return .selected(match)
  }

  struct DeleteOutcome: Equatable {
    let presentBefore: [String]
    let absentAfter: [String]
  }

  static func deleteOutcome(presentBefore: [String], stillPresentAfter: [String]) -> DeleteOutcome {
    let remaining = Set(stillPresentAfter)
    return DeleteOutcome(
      presentBefore: presentBefore,
      absentAfter: presentBefore.filter { !remaining.contains($0) }
    )
  }

  static func uncachedConfiguration(
    headers: [String: String],
    cookieSnapshot: [HTTPCookie],
    userAgent: String
  ) -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    config.httpShouldSetCookies = true
    config.timeoutIntervalForRequest = 60
    for cookie in cookieSnapshot {
      config.httpCookieStorage?.setCookie(cookie)
    }
    var allHeaders = headers
    allHeaders["User-Agent"] = allHeaders["User-Agent"] ?? userAgent
    config.httpAdditionalHeaders = allHeaders
    return config
  }

  static let unknownModification: Int64 = -1

  static func modificationMs(_ date: Date?) -> Int64 {
    date.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? unknownModification
  }

  static func changedSinceExpected(
    requested: [String],
    currentModificationMs: [String: Int64],
    expectedModificationMs: [String: Int64]
  ) -> [String] {
    requested.filter { id in
      guard let current = currentModificationMs[id] else { return false }
      return expectedModificationMs[id] != current
    }
  }

  static func orderedPresent(requested: [String], found: Set<String>) -> [String] {
    var seen = Set<String>()
    return requested.filter { found.contains($0) && seen.insert($0).inserted }
  }
}

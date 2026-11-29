import CryptoKit
import Foundation
import Photos

class PhotosArchiveApiImpl: ImmichPlugin, PhotosArchiveApi {
  private let hashQueue = DispatchQueue(label: "app.alextran.immich.archive.hash")
  private var activeRequests: [PHAssetResourceDataRequestID] = []
  private let requestsLock = NSLock()
  private var uncachedSession: URLSession?

  private func currentAuthorization() -> PHAuthorizationStatus {
    PHPhotoLibrary.authorizationStatus(for: .readWrite)
  }

  func getAuthorizationStatus() throws -> String {
    ArchiveNativeLogic.authorizationName(currentAuthorization())
  }

  private func fetchAssetsIncludingHidden(_ ids: [String]) -> [String: PHAsset] {
    let options = PHFetchOptions()
    options.includeHiddenAssets = true
    options.includeAllBurstAssets = true
    var assets: [String: PHAsset] = [:]
    PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options).enumerateObjects { asset, _, _ in
      assets[asset.localIdentifier] = asset
    }
    return assets
  }

  private func albums(containing asset: PHAsset) -> [PlatformArchiveAlbum] {
    var result: [PlatformArchiveAlbum] = []
    for type in [PHAssetCollectionType.album, .smartAlbum] {
      let collections = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: type, options: nil)
      collections.enumerateObjects { collection, _, _ in
        let isShared = collection.assetCollectionSubtype == .albumCloudShared
          || collection.assetCollectionSubtype == .albumMyPhotoStream
        let kind = isShared ? "cloudShared" : (type == .smartAlbum ? "smartAlbum" : "album")
        result.append(PlatformArchiveAlbum(
          id: collection.localIdentifier,
          name: collection.localizedTitle ?? "",
          kind: kind,
          isShared: isShared
        ))
      }
    }
    return result.sorted { $0.id < $1.id }
  }

  private func manifest(for asset: PHAsset, authorization: String) -> PlatformResourceManifest {
    let resources = PHAssetResource.assetResources(for: asset).map { resource in
      PlatformArchiveResource(
        kind: ArchiveNativeLogic.kindName(resource.type),
        uti: resource.uniformTypeIdentifier,
        originalFilename: resource.originalFilename,
        isCurrentHint: resource.isCurrent
      )
    }
    let location = asset.location
    return PlatformResourceManifest(
      assetId: asset.localIdentifier,
      found: true,
      mediaType: Int64(asset.mediaType.rawValue),
      mediaSubtypes: Int64(asset.mediaSubtypes.rawValue),
      playbackStyle: Int64(asset.playbackStyle.rawValue),
      isHidden: asset.isHidden,
      pixelWidth: Int64(asset.pixelWidth),
      pixelHeight: Int64(asset.pixelHeight),
      durationMs: Int64((asset.duration * 1000).rounded()),
      creationDateMs: asset.creationDate.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) },
      modificationDateMs: asset.modificationDate.map { ArchiveNativeLogic.modificationMs($0) },
      latitude: location?.coordinate.latitude,
      longitude: location?.coordinate.longitude,
      altitude: location?.altitude,
      horizontalAccuracy: location?.horizontalAccuracy,
      isFavorite: asset.isFavorite,
      sourceType: Int64(asset.sourceType.rawValue),
      burstIdentifier: asset.burstIdentifier,
      representsBurst: asset.representsBurst,
      resources: resources,
      albums: albums(containing: asset),
      authorization: authorization
    )
  }

  private static func notFoundManifest(_ id: String, authorization: String) -> PlatformResourceManifest {
    PlatformResourceManifest(
      assetId: id,
      found: false,
      mediaType: 0,
      mediaSubtypes: 0,
      playbackStyle: 0,
      isHidden: false,
      pixelWidth: 0,
      pixelHeight: 0,
      durationMs: 0,
      isFavorite: false,
      sourceType: 0,
      representsBurst: false,
      resources: [],
      albums: [],
      authorization: authorization
    )
  }

  func getResourceManifests(assetIds: [String], completion: @escaping (Result<[PlatformResourceManifest], Error>) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self else { return }
      let authorization = ArchiveNativeLogic.authorizationName(self.currentAuthorization())
      let assets = self.fetchAssetsIncludingHidden(assetIds)
      let manifests = assetIds.map { id -> PlatformResourceManifest in
        guard let asset = assets[id] else {
          return Self.notFoundManifest(id, authorization: authorization)
        }
        return self.manifest(for: asset, authorization: authorization)
      }
      self.completeWhenActive(for: completion, with: .success(manifests))
    }
  }

  func hashResource(
    assetId: String,
    kind: String,
    allowNetworkAccess: Bool,
    completion: @escaping (Result<PlatformResourceHash, Error>) -> Void
  ) {
    hashQueue.async { [weak self] in
      guard let self else { return }
      let finish: (PlatformResourceHash) -> Void = { self.completeWhenActive(for: completion, with: .success($0)) }
      guard let asset = self.fetchAssetsIncludingHidden([assetId])[assetId] else {
        return finish(PlatformResourceHash(assetId: assetId, kind: kind, byteCount: 0, errorCode: ArchiveNativeErrorCode.notFound))
      }
      let resources = PHAssetResource.assetResources(for: asset)
      let resource: PHAssetResource
      switch ArchiveNativeLogic.selectSingle(resources, kind: kind, kindOf: { ArchiveNativeLogic.kindName($0.type) }) {
      case .selected(let selected):
        resource = selected
      case .failure(let code):
        return finish(PlatformResourceHash(assetId: assetId, kind: kind, byteCount: 0, errorCode: code))
      }

      let options = PHAssetResourceRequestOptions()
      options.isNetworkAccessAllowed = allowNetworkAccess
      var hasher = Insecure.SHA1()
      var byteCount: Int64 = 0
      var requestId: PHAssetResourceDataRequestID = 0
      requestId = PHAssetResourceManager.default().requestData(
        for: resource,
        options: options,
        dataReceivedHandler: { data in
          hasher.update(data: data)
          byteCount += Int64(data.count)
        },
        completionHandler: { error in
          self.removeRequest(requestId)
          if let error = error as? PHPhotosError, error.code == .userCancelled {
            return finish(PlatformResourceHash(assetId: assetId, kind: kind, byteCount: 0, errorCode: ArchiveNativeErrorCode.cancelled))
          }
          if let error {
            return finish(PlatformResourceHash(
              assetId: assetId,
              kind: kind,
              byteCount: 0,
              errorCode: ArchiveNativeErrorCode.readFailed,
              error: error.localizedDescription
            ))
          }
          finish(PlatformResourceHash(
            assetId: assetId,
            kind: kind,
            sha1: Data(hasher.finalize()).base64EncodedString(),
            byteCount: byteCount
          ))
        }
      )
      self.addRequest(requestId)
    }
  }

  private func addRequest(_ id: PHAssetResourceDataRequestID) {
    requestsLock.lock()
    activeRequests.append(id)
    requestsLock.unlock()
  }

  private func removeRequest(_ id: PHAssetResourceDataRequestID) {
    requestsLock.lock()
    activeRequests.removeAll { $0 == id }
    requestsLock.unlock()
  }

  func cancelHash() throws {
    requestsLock.lock()
    let requests = activeRequests
    activeRequests.removeAll()
    requestsLock.unlock()
    for request in requests {
      PHAssetResourceManager.default().cancelDataRequest(request)
    }
  }

  func deleteAssets(
    assetIds: [String],
    expectedModificationMs: [String: Int64],
    completion: @escaping (Result<PlatformArchiveDeleteResult, Error>) -> Void
  ) {
    let authBefore = ArchiveNativeLogic.authorizationName(currentAuthorization())
    let assetsBefore = fetchAssetsIncludingHidden(assetIds)
    let changedBefore = ArchiveNativeLogic.changedSinceExpected(
      requested: assetIds,
      currentModificationMs: assetsBefore.mapValues { ArchiveNativeLogic.modificationMs($0.modificationDate) },
      expectedModificationMs: expectedModificationMs
    )
    let unchanged = assetIds.filter { !changedBefore.contains($0) }
    let presentBefore = ArchiveNativeLogic.orderedPresent(requested: unchanged, found: Set(assetsBefore.keys))

    let respond: (Bool, String?) -> Void = { [weak self] success, error in
      guard let self else { return }
      let stillPresent = Array(self.fetchAssetsIncludingHidden(presentBefore).keys)
      let outcome = ArchiveNativeLogic.deleteOutcome(presentBefore: presentBefore, stillPresentAfter: stillPresent)
      let authAfter = ArchiveNativeLogic.authorizationName(self.currentAuthorization())
      self.completeWhenActive(for: completion, with: .success(PlatformArchiveDeleteResult(
        requested: assetIds,
        changedBefore: changedBefore,
        presentBefore: outcome.presentBefore,
        success: success,
        error: error,
        absentAfter: outcome.absentAfter,
        authBefore: authBefore,
        authAfter: authAfter
      )))
    }

    guard authBefore == "authorized" else {
      return respond(false, ArchiveNativeErrorCode.noFullAccess)
    }
    guard !presentBefore.isEmpty else {
      return respond(false, ArchiveNativeErrorCode.nothingPresent)
    }

    let toDelete = presentBefore.compactMap { assetsBefore[$0] }
    PHPhotoLibrary.shared().performChanges({
      PHAssetChangeRequest.deleteAssets(toDelete as NSArray)
    }, completionHandler: { success, error in
      if success {
        return respond(true, nil)
      }
      if let error = error as? PHPhotosError, error.code == .userCancelled {
        return respond(false, ArchiveNativeErrorCode.userCancelled)
      }
      let nsError = error as NSError?
      if nsError?.domain == NSCocoaErrorDomain && nsError?.code == NSUserCancelledError {
        return respond(false, ArchiveNativeErrorCode.userCancelled)
      }
      respond(false, "\(ArchiveNativeErrorCode.deleteFailed): \(error?.localizedDescription ?? "unknown")")
    })
  }

  func createUncachedSession() throws -> Int64 {
    let config = ArchiveNativeLogic.uncachedConfiguration(
      headers: UserDefaults.group.dictionary(forKey: HEADERS_KEY) as? [String: String] ?? [:],
      cookieSnapshot: URLSessionManager.cookieStorage.cookies ?? [],
      userAgent: URLSessionManager.userAgent
    )
    let session = URLSession(configuration: config, delegate: URLSessionManager.shared.delegate, delegateQueue: nil)
    uncachedSession?.finishTasksAndInvalidate()
    uncachedSession = session
    return Int64(Int(bitPattern: Unmanaged.passUnretained(session).toOpaque()))
  }
}

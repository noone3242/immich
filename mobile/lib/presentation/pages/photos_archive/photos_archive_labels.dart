import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/generated/translations.g.dart';

String archiveClassificationLabel(Translations t, ArchiveClassification classification) => switch (classification) {
  ArchiveClassification.photo => t.photos_archive_classification_photo,
  ArchiveClassification.livePhoto => t.photos_archive_classification_live_photo,
  ArchiveClassification.video => t.photos_archive_classification_video,
  ArchiveClassification.notFound => t.photos_archive_block_not_found,
  ArchiveClassification.hidden => t.photos_archive_block_hidden,
  ArchiveClassification.noFullAccess => t.photos_archive_block_no_full_access,
  ArchiveClassification.editedOriginalNotArchived => t.photos_archive_block_edited,
  ArchiveClassification.unsupportedResourceSet => t.photos_archive_block_unsupported_resources,
  ArchiveClassification.sharedOrNotInLibrary => t.photos_archive_block_shared,
};

String archiveBlockReasonLabel(Translations t, ArchiveBlockReason reason) => switch (reason) {
  ArchiveBlockReason.notUploaded => t.photos_archive_block_not_uploaded,
  ArchiveBlockReason.notFound => t.photos_archive_block_not_found,
  ArchiveBlockReason.hidden => t.photos_archive_block_hidden,
  ArchiveBlockReason.noFullAccess => t.photos_archive_block_no_full_access,
  ArchiveBlockReason.editedOriginalNotArchived => t.photos_archive_block_edited,
  ArchiveBlockReason.unsupportedResourceSet => t.photos_archive_block_unsupported_resources,
  ArchiveBlockReason.iCloudOnlyNotAllowed => t.photos_archive_block_icloud_only,
  ArchiveBlockReason.remoteNotEligible => t.photos_archive_block_remote_not_eligible,
  ArchiveBlockReason.remoteMismatch => t.photos_archive_block_remote_mismatch,
  ArchiveBlockReason.livePhotoMotionMissing => t.photos_archive_block_live_photo_motion_missing,
  ArchiveBlockReason.snapshotNotSynced => t.photos_archive_block_snapshot_not_synced,
  ArchiveBlockReason.albumRemoteMissing => t.photos_archive_block_album_remote_missing,
  ArchiveBlockReason.albumNotConfirmed => t.photos_archive_block_album_not_confirmed,
  ArchiveBlockReason.photosChanged => t.photos_archive_block_photos_changed,
  ArchiveBlockReason.verifyFailed => t.photos_archive_block_verify_failed,
  ArchiveBlockReason.proofExpired => t.photos_archive_block_proof_expired,
  ArchiveBlockReason.scopeChanged => t.photos_archive_block_scope_changed,
  ArchiveBlockReason.networkError => t.photos_archive_block_network_error,
  ArchiveBlockReason.remoteRejected => t.photos_archive_block_remote_rejected,
  ArchiveBlockReason.sharedOrNotInLibrary => t.photos_archive_block_shared,
  ArchiveBlockReason.favoriteNotSynced => t.photos_archive_block_favorite_not_synced,
  ArchiveBlockReason.cleanupRunning => t.photos_archive_block_cleanup_running,
};

String archiveStopReasonLabel(Translations t, String reason) => switch (reason) {
  'disabled' => t.photos_archive_stop_disabled,
  'serverUnsupported' => t.photos_archive_server_unsupported,
  'noFullAccess' => t.photos_archive_block_no_full_access,
  'notLoggedIn' => t.photos_archive_stop_not_logged_in,
  'syncFailed' => t.photos_archive_stop_sync_failed,
  _ => reason,
};

import 'package:flutter/foundation.dart';

/// A single frame request for `LightCompressor.getVideoThumbnails`.
@immutable
class ThumbnailRequest {
  /// Creates a request for the frame at [positionInMs] with the given
  /// [quality]; set [exact] for the frame at that time rather than the nearest
  /// keyframe.
  const ThumbnailRequest({
    required this.positionInMs,
    this.quality = 50,
    this.exact = false,
  });

  /// Timecode of the frame to grab, in milliseconds. Negative values are
  /// floored to `0`; the native side also clamps to the video duration.
  final int positionInMs;

  /// JPEG quality from `0` (smallest) to `100` (best). Defaults to `50`.
  final int quality;

  /// Whether to grab the frame at (or nearest to) [positionInMs] rather than
  /// the nearest keyframe.
  ///
  /// `false` (the default) returns the nearest keyframe, which is fast but can
  /// be a second or more away from [positionInMs] — how far depends on the
  /// source's keyframe interval. `true` decodes forward from the previous
  /// keyframe to the requested time, so it is slower.
  final bool exact;

  /// The map form sent over the platform channel, with values clamped to their
  /// valid ranges so the natives receive sane input.
  Map<String, dynamic> toMap() => <String, dynamic>{
        'positionInMs': positionInMs < 0 ? 0 : positionInMs,
        'quality': quality.clamp(0, 100),
        'exact': exact,
      };
}

import 'package:flutter/material.dart';

/// Keep the Material slider's portal inside its own overlay. This preserves
/// keyboard, screen-reader and value-indicator behavior while avoiding orphan
/// semantics updates in pushed/scrolling settings routes on the pinned SDK.
/// Upstream: https://github.com/flutter/flutter/issues/190357
class StableSlider extends StatelessWidget {
  const StableSlider({super.key, required this.child});
  final Slider child;
  @override
  Widget build(BuildContext context) => Overlay.wrap(
    alwaysSizeToContent: true,
    clipBehavior: Clip.none,
    child: child,
  );
}

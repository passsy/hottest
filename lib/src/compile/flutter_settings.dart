/// Dart source for the generated entry of a Flutter project, which reads
/// the settings a test can change and leave to the next test of its file:
/// sizes, paddings and pixel ratios of the views, the surface size, locale,
/// text scale, brightness and the other platform values, the platform
/// override and the time dilation.
///
/// Every test file starts in a fresh engine, where they have their defaults.
/// A test that relies on a value an earlier test of its file left behind
/// fails when it runs without that test, see `_changedSettings` in
/// `worker.dart`, which tells which of these values differ.
///
/// The code calls what newer Flutter versions added through `dynamic`, so
/// the entry compiles on older ones too.
const flutterSettingsImports = '''
import 'package:flutter/foundation.dart' as flutter_foundation;
import 'package:flutter/painting.dart' as flutter_painting;
import 'package:flutter/scheduler.dart' as flutter_scheduler;
import 'package:flutter/services.dart' as flutter_services;
import 'package:flutter/widgets.dart' as flutter_widgets;
''';

/// See [flutterSettingsImports].
const flutterSettingsSource = r'''
/// The binding when it has the widgets layer. Flutter's own tests also
/// install a bare BindingBase, whose instance getters assert.
flutter_widgets.WidgetsBinding? _widgetsBinding() {
  if (flutter_foundation.BindingBase.debugBindingType() == null) {
    return null;
  }
  try {
    return flutter_widgets.WidgetsBinding.instance;
  } on Object {
    return null;
  }
}

/// The settings a test can leave behind, by the name a test sets them with.
Map<String, String> _flutterSettings() {
  final binding = _widgetsBinding();
  if (binding == null) {
    return const {};
  }
  final dispatcher = binding.platformDispatcher;
  final views = dispatcher.views.toList();
  final surface = _surfaceConstraints(binding);
  return {
    for (final (i, view) in views.indexed)
      ...{
        'physicalSize': view.physicalSize,
        'devicePixelRatio': view.devicePixelRatio,
        'padding': view.padding,
        'viewInsets': view.viewInsets,
        'viewPadding': view.viewPadding,
      }.map((name, value) => MapEntry('${views.length == 1 ? 'view' : 'views[$i]'}.$name', '$value')),
    if (surface != null) 'surface size': surface,
    'platformDispatcher.locales': '${dispatcher.locales}',
    'platformDispatcher.textScaleFactor': '${dispatcher.textScaleFactor}',
    'platformDispatcher.platformBrightness': '${dispatcher.platformBrightness}',
    'platformDispatcher.alwaysUse24HourFormat': '${dispatcher.alwaysUse24HourFormat}',
    'platformDispatcher.accessibilityFeatures': '${dispatcher.accessibilityFeatures}',
    'debugDefaultTargetPlatformOverride': '${flutter_foundation.debugDefaultTargetPlatformOverride}',
    'timeDilation': '${flutter_scheduler.timeDilation}',
  };
}

/// What the views lay out in while a `setSurfaceSize` is in place, null
/// while they lay out in their own size, before the first frame, and on an
/// older Flutter without `renderViews`.
String? _surfaceConstraints(flutter_widgets.WidgetsBinding binding) {
  try {
    final dynamic renderViews = (binding as dynamic).renderViews;
    final set = [
      for (final renderView in renderViews)
        if (renderView.configuration.logicalConstraints !=
            flutter_widgets.BoxConstraints.tight(renderView.flutterView.physicalSize / renderView.flutterView.devicePixelRatio))
          '${renderView.configuration.logicalConstraints}',
    ];
    return set.isEmpty ? null : set.join(', ');
  } on NoSuchMethodError {
    return null;
  }
}

/// Calls [onFontsLoaded] when this isolate loads custom fonts into
/// `flutter_tester`'s process-global `FontCollection`.
///
/// `onPlatformMessage` hears of them without a binding, so also when a
/// `flutter_test_config.dart` installs one and loads fonts right after. It is
/// deprecated: a Flutter without it falls back to
/// `PaintingBinding.instance.systemFonts`, which misses the fonts loaded
/// before there is a binding to listen to.
bool _watchSystemFonts(void Function() onFontsLoaded) {
  try {
    (ui.PlatformDispatcher.instance as dynamic).onPlatformMessage = (dynamic name, dynamic data, dynamic callback) {
      if (name == 'flutter/system') {
        try {
          final dynamic message = flutter_services.SystemChannels.system.codec.decodeMessage(data);
          if (message is Map && message['type'] == 'fontsChange') {
            onFontsLoaded();
          }
        } on FormatException {
          // A test's own message, for its handler.
        }
      }
      // What the dispatcher does without an onPlatformMessage.
      ui.channelBuffers.push(name, data, callback ?? (dynamic _) {});
    };
    return true;
  } on NoSuchMethodError {
    // Falls back to systemFonts.
  }
  if (flutter_foundation.BindingBase.debugBindingType() == null) {
    return false;
  }
  try {
    final dynamic binding = flutter_painting.PaintingBinding.instance;
    binding.systemFonts.addListener(onFontsLoaded);
    return true;
  } on Object {
    return false;
  }
}
''';

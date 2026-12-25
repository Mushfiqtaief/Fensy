// ignore_for_file: constant_identifier_names

import 'dart:io';

import 'package:freezed_annotation/freezed_annotation.dart';

enum SupportPlatform {
  Windows,
  MacOS,
  Linux,
  Android;

  static SupportPlatform get currentPlatform {
    if (Platform.isWindows) {
      return SupportPlatform.Windows;
    } else if (Platform.isMacOS) {
      return SupportPlatform.MacOS;
    } else if (Platform.isLinux) {
      return SupportPlatform.Linux;
    } else if (Platform.isAndroid) {
      return SupportPlatform.Android;
    }
    throw UnsupportedError('Unsupported platform: ${Platform.operatingSystem}');
  }
}

enum GroupType {
  @JsonValue('select')
  Selector('select'),
  @JsonValue('url-test')
  URLTest('url-test'),
  @JsonValue('fallback')
  Fallback('fallback'),
  @JsonValue('load-balance')
  LoadBalance('load-balance'),
  @JsonValue('relay')
  Relay('relay');

  final String value;

  const GroupType(this.value);

  static GroupType parse(String type) {
    return switch (type.toLowerCase()) {
      'url-test' || 'urltest' => URLTest,
      'select' || 'selector' => Selector,
      'fallback' => Fallback,
      'load-balance' || 'loadbalance' => LoadBalance,
      'relay' => Relay,
      String() => throw UnimplementedError(),
    };
  }

  /// The core refuses a relay group, so it stays parseable but unofferable.
  static List<GroupType> get selectableValues =>
      values.where((item) => item != Relay).toList();
}

enum Mode { rule, global, direct }

enum ViewMode { mobile, laptop, desktop }

enum LogLevel { debug, info, warning, error, silent }

enum TrafficUnit { B, KB, MB, GB, TB }

enum ProfileType { file, url, custom }

enum FindProcessMode { always, off }

enum InterfaceNameMode { clear, follow, custom }

enum ProxiesLayout { loose, standard, tight }

enum DnsMode {
  normal,
  @JsonValue('fake-ip')
  fakeIp,
  @JsonValue('redir-host')
  redirHost,
  hosts,
}

enum FakeIpFilterMode { blacklist, whitelist, rule }

enum DashboardWidget {
  currentOutbound,
  networkSpeed,
  outboundMode,
  vpnButton(platforms: [SupportPlatform.Android]),
  networkTakeover(platforms: [SupportPlatform.Linux, SupportPlatform.MacOS, SupportPlatform.Windows]),
  serviceStatus,
  profiles,
  proxyGroups,
  connectionStats,
  intranetIp,
  memoryInfo;

  final List<SupportPlatform> platforms;

  const DashboardWidget({this.platforms = SupportPlatform.values});
}

enum IpType { residential, mobile, business, hosting }

enum IpQualityLevel { good, normal, risky }

enum ExtendType { standard, script }

enum TabAnimation { slide, fade }

enum LiquidGlassMode { none, standard, ultra }

enum Language { yaml, javaScript, json }

enum CoreStatus { connecting, connected, disconnected }

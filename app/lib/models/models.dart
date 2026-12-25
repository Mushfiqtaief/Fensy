import 'package:fensy/enum/enum.dart';

class IpInfo {
  final String ip;
  final String? countryCode;
  final String? organization;

  const IpInfo({
    required this.ip,
    this.countryCode,
    this.organization,
  });
}

class IpQuality {
  final String ip;
  final String? countryCode;
  final String? organization;
  final int? asn;
  final IpQualityLevel level;
  final IpType type;

  const IpQuality({
    required this.ip,
    this.countryCode,
    this.organization,
    this.asn,
    this.level = IpQualityLevel.good,
    this.type = IpType.residential,
  });
}

class SubscriptionInfo {
  final int upload;
  final int download;
  final int total;
  final DateTime? expire;

  const SubscriptionInfo({
    this.upload = 0,
    this.download = 0,
    this.total = 0,
    this.expire,
  });
}

class Profile {
  final String id;
  final String name;
  final ProfileType type;
  final String url;
  final DateTime updatedAt;
  final int total;
  final int upload;
  final int download;
  final int? expire;
  final bool isManaged;
  final ExtendType extendType;

  const Profile({
    required this.id,
    required this.name,
    this.type = ProfileType.url,
    this.url = '',
    required this.updatedAt,
    this.total = 0,
    this.upload = 0,
    this.download = 0,
    this.expire,
    this.isManaged = false,
    this.extendType = ExtendType.standard,
  });

  String get realLabel => name;
  String get updatingKey => id;
  DateTime get lastUpdateDate => updatedAt;
  SubscriptionInfo get subscriptionInfo => SubscriptionInfo(
        upload: upload,
        download: download,
        total: total,
        expire: expire != null
            ? DateTime.fromMillisecondsSinceEpoch(expire!)
            : null,
      );
}

class ExternalProvider {
  final String name;
  final String type;
  final int count;

  const ExternalProvider({
    required this.name,
    this.type = 'Proxy',
    this.count = 0,
  });
}

class Proxy {
  final String name;
  final String type;

  const Proxy({required this.name, this.type = 'Shadowsocks'});
}

class Group {
  final String name;
  final GroupType type;
  final String now;
  final List<String> all;
  final String? testUrl;

  const Group({
    required this.name,
    this.type = GroupType.Selector,
    this.now = '',
    this.all = const [],
    this.testUrl,
  });
}

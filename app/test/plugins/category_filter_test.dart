import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';

void main() {
  test('isNonVideoCategory flags software, games, and PC utilities', () {
    expect(YamlSourceEngine.isNonVideoCategory('PC Software'), isTrue);
    expect(YamlSourceEngine.isNonVideoCategory('Software'), isTrue);
    expect(YamlSourceEngine.isNonVideoCategory('PC Games'), isTrue);
    expect(YamlSourceEngine.isNonVideoCategory('Windows Applications'), isTrue);
    expect(YamlSourceEngine.isNonVideoCategory('Operating Systems'), isTrue);
    expect(YamlSourceEngine.isNonVideoCategory('Utilities & Drivers'), isTrue);
    expect(YamlSourceEngine.isNonVideoCategory('Comic & Magazine Books'), isTrue);
    expect(YamlSourceEngine.isNonVideoCategory('Android Apps (APK)'), isTrue);
    expect(YamlSourceEngine.isNonVideoCategory('E-Books & Tutorials'), isTrue);

    expect(YamlSourceEngine.isNonVideoCategory('English Movies (1080p)'), isFalse);
    expect(YamlSourceEngine.isNonVideoCategory('TV Series (Hindi)'), isFalse);
    expect(YamlSourceEngine.isNonVideoCategory('Anime Series'), isFalse);
    expect(YamlSourceEngine.isNonVideoCategory('Featured Movies'), isFalse);
    // Word-boundary regression: 'app' must not match inside ordinary words.
    expect(YamlSourceEngine.isNonVideoCategory('Happiness'), isFalse);
    expect(YamlSourceEngine.isNonVideoCategory('Apples of Discord'), isFalse);
    expect(YamlSourceEngine.isNonVideoCategory('Mobile Apps & Games'), isTrue);
  });

  test('isNonVideoMedia flags executables, archives, and disk images', () {
    expect(YamlSourceEngine.isNonVideoMedia('Adobe Photoshop 2024 v25.exe'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('Grand Theft Auto V.zip'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('Windows 11 23H2 Pro.iso'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('Setup Crack.rar'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('Grand Theft Auto.apk'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('Python Cookbook 3rd Edition.pdf'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('Batman comic issue 1.cbr'), isTrue);

    expect(YamlSourceEngine.isNonVideoMedia('Dune: Part Two (2024) [1080p]'), isFalse);
    expect(YamlSourceEngine.isNonVideoMedia('Shogun S01E05 720p WEB-DL'), isFalse);
    expect(YamlSourceEngine.isNonVideoMedia('Bulbuli - Coke Studio Bangla.mp4'), isFalse);

    // Title keyword & package tests without extension dots
    expect(YamlSourceEngine.isNonVideoMedia('Circle Network Apk'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('Smart Switch PC Setup Samsung'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('PCmover Enterprise 11.1.1011.56'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('adobe after effects cs4 (PC)'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('ModelSim (PC)'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('EaseUS Todo PCTrans Professional'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('MediCat USB - A Multiboot Linux Toolkit'), isTrue);
    expect(YamlSourceEngine.isNonVideoMedia('HP ProBook 645 G4 Notebook PC Audio Driver'), isTrue);
  });
}

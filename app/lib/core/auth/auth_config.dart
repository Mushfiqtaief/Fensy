abstract final class AuthConfig {
  static const String apiBaseUrl = String.fromEnvironment(
    'FENSY_API_URL',
    defaultValue: 'http://192.3.180.227:8090',
  );

  static const String quicAddr = String.fromEnvironment(
    'FENSY_QUIC_ADDR',
    defaultValue: '192.3.180.227:4244',
  );

  static const String quicAlpn = 'fensy-quic';
  static const String appVersion = '2.2.8';

  /// Pinned Ed25519 public key of the Fensy VPS Sealed Vault (`fp=ecb1e4dc6ec0a52e`).
  static const String vaultServerSigningPubKey = String.fromEnvironment(
    'FENSY_VAULT_PUBKEY',
    defaultValue: 'sLz+mW4jevUh9mAbmCzfWyavn+W+1oye5W/YZrVmE2w=',
  );
}

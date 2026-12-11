import 'package:flutter/foundation.dart';

class AppInfo {
  static const String version = '5.5.0';
  static const String buildNumber = '181';

  static const String gitCommit = String.fromEnvironment('GIT_COMMIT');
  static String get shortGitCommit =>
      gitCommit.length > 8 ? gitCommit.substring(0, 8) : gitCommit;

  /// The version shown to people; debug builds stay internal.
  static String get displayVersion => versionLabel();

  @visibleForTesting
  static String versionLabel({bool debug = kDebugMode}) =>
      debug ? 'Internal' : version;

  static const String appName = 'MornyeXShuffle';
  static const String license = 'LGPL-3.0-only';
  static const String copyright = '© 2026 Zarz Eleutherius';

  static const String mobileAuthor = 'zarzet';
  static const String forkMaintainer = 'unravel77-7';

  static const String upstreamGithubRepo = 'mornyeapp/Mornye';
  static const String upstreamGithubUrl =
      'https://github.com/$upstreamGithubRepo';

  static const String githubRepo = 'unravel77-7/Mornye';
  static const String githubUrl = 'https://github.com/$githubRepo';

  /// Fork releases (mobile + desktop) are published in [githubRepo].
  static const String desktopGithubRepo = 'unravel77-7/Mornye';
  // The server keeps the endpoint name from before the rename.
  static const String remoteConfigApiUrl =
      'https://api.zarz.moe/v1/spotiflac-mobile/config';

  static const String kofiUrl = 'https://ko-fi.com/zarzet';
  static const String githubSponsorsUrl = 'https://github.com/sponsors/zarzet/';
}

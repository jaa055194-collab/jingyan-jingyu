/// 应用内更新的内部响应约定：模块只描述文件，发送由 `dart:io` 适配层完成。
///
/// 这些响应头是**进程内部**的模块 ↔ 适配层通道，绝不能出现在对客户端的
/// 响应里：`http_server.dart` 在写出前剥掉它们，并负责真正流式发送文件。
library;

import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'app_release.dart';

/// 携带要发送文件绝对路径的内部响应头。
const String appReleaseFileHeader = 'x-jingyu-response-file';

/// 携带下载文件名（用于 Content-Disposition）的内部响应头。
const String appReleaseFileNameHeader = 'x-jingyu-response-filename';

/// 客户端期望的 APK MIME 类型。
const String appReleaseMimeType = 'application/vnd.android.package-archive';

/// 为安装包构造一个"流式发送该文件"的响应。
HostResponse appReleaseDownloadResponse(AppRelease release) => HostResponse(
  200,
  headers: {
    appReleaseFileHeader: release.path,
    appReleaseFileNameHeader: release.fileName,
    'content-type': appReleaseMimeType,
    'cache-control': 'no-store',
  },
);

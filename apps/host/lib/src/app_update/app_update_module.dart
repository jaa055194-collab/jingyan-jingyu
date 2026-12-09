/// 应用内更新模块：清单与安装包下载。
///
/// 两个路由都需要登录（`Access.authenticated`，框架默认）：安装包来自管理员
/// 上传到宿主目录的文件，不向匿名请求开放。
///
/// 模块本身不读文件内容：`GET Routes.appUpdateDownload` 返回一个带内部响应
/// 头的 `HostResponse`，由 `http_server.dart` 的 dart:io 适配层流式发送。
/// 这样清单与下载选择逻辑可以在纯单元测试里调用。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'app_release.dart';
import 'app_release_response.dart';

final class AppUpdateModule extends HostModule {
  AppUpdateModule({required this.store});

  final AppReleaseStore store;

  @override
  String get name => 'app_update';

  @override
  Future<void> configure(HostServices services) async {
    services.provide<AppReleaseStore>(store, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(Routes.appUpdate, (request) async {
      if (request.query.isNotEmpty || request.body != null) {
        return HostResponse.failure(
          const Failure(FailureCode.invalidArgument, 'Invalid update query'),
        );
      }
      final release = await store.latest();
      if (release == null) {
        return HostResponse(
          200,
          json: const {'available': false},
          headers: const {'cache-control': 'no-store'},
        );
      }
      final path = Routes.appUpdateDownload.replaceAll(
        '{fileName}',
        Uri.encodeComponent(release.fileName),
      );
      return HostResponse(
        200,
        json: release.toManifest(downloadPath: path),
        headers: const {'cache-control': 'no-store'},
      );
    });

    router.get(Routes.appUpdateDownload, (request) async {
      if (request.query.isNotEmpty || request.body != null) {
        return HostResponse.failure(
          const Failure(FailureCode.invalidArgument, 'Invalid update download'),
        );
      }
      final fileName = request.pathParams['fileName'] ?? '';
      final release = await store.byFileName(fileName);
      if (release == null) {
        // 与框架一致：不存在与不可见都按 404，避免探测目录内容。
        return HostResponse.failure(
          const Failure(FailureCode.notFound, 'Release not found'),
        );
      }
      return appReleaseDownloadResponse(release);
    });
  }
}

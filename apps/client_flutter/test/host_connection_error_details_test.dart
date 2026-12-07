import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

void main() {
  test('preserves only whitelisted sanitized AC-12 error details', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = HttpStatus.forbidden;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'error': 'forbidden',
          'category': 'realPerson',
          'dailyCap': 5,
          'providerDetail': 'secret provider output',
        }),
      );
      await request.response.close();
    });

    final connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture',
    );
    addTearDown(connection.close);

    HostRequestException? caught;
    try {
      await connection.request('POST', '/ac12');
    } on HostRequestException catch (error) {
      caught = error;
    }
    expect(caught, isNotNull);
    expect(caught!.failure.details, {'category': 'realPerson', 'dailyCap': 5});
    expect(caught.failure.message, isNot(contains('secret provider output')));
  });

  test('keeps the authentication renewal marker unchanged', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = HttpStatus.unauthorized;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': 'unauthenticated'}));
      await request.response.close();
    });

    final connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture',
      onUnauthorized: () async => false,
    );
    addTearDown(connection.close);

    await expectLater(
      connection.request('GET', '/ac12'),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.details,
          'details',
          {'authenticationRenewalFailed': true},
        ),
      ),
    );
  });
}

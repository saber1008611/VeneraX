import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/image_translation/llm_translator.dart';

void main() {
  test(
    'streamed dialogue stays aligned and sends only relevant names',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      appdata.settings['imageTranslationProviders'] = [
        LlmProvider(
          id: 'local',
          name: 'local',
          url: 'http://127.0.0.1:${server.port}/v1',
          key: 'dummy',
          model: 'test',
        ).toJson(),
      ];
      final requests = <Map>[];
      server.listen((request) async {
        final input =
            jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        requests.add(input);
        final response = request.response;
        response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        for (final part in [
          '{"lines":[{"id":1,"text":"明天见"},',
          '{"id":"0","text":"你好，小明"}]}',
        ]) {
          final event = jsonEncode({
            'choices': [
              {
                'delta': {'content': part},
              },
            ],
          });
          response.write('data: $event\n\n');
          await response.flush();
        }
        response.write('data: [DONE]\n\n');
        await response.close();
      });
      final progress = <int>[];
      final result = await LlmTranslator.translateBatch(
        ['Hello, Ming', 'See you tomorrow'],
        'zh',
        sourceLang: 'en',
        glossary: const {'Ming': '小明', 'Sue': '苏'},
        progress: (d, t) => progress.add(d),
      );
      expect(result.texts, ['你好，小明', '明天见']);
      expect(requests.single['stream'], isTrue);
      final payload = jsonDecode(requests.single['messages'].last['content']);
      expect(payload['glossary'], {'Ming': '小明'});
      expect(progress, contains(1));
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );
}

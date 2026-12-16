import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/services/api_client.dart';

void main() {
  test('baseUrl 规范化与 ws 地址解析', () {
    final api = ApiClient('http://127.0.0.1:8080/');
    expect(api.baseUrl, 'http://127.0.0.1:8080');
    expect(
      api.resolveWsUrl('/ws/signal?role=app&session_id=s1&token=t1'),
      'ws://127.0.0.1:8080/ws/signal?role=app&session_id=s1&token=t1',
    );
  });

  test('https 服务器解析为 wss 并保留路径前缀', () {
    final api = ApiClient('https://music.example.com:8443/prefix/');
    expect(api.baseUrl, 'https://music.example.com:8443/prefix');
    expect(
      api.resolveWsUrl('/ws/signal?role=app'),
      'wss://music.example.com:8443/prefix/ws/signal?role=app',
    );
  });

  test('缺少协议时自动补全 http', () {
    final api = ApiClient('123.207.233.249:8080');
    expect(api.baseUrl, 'http://123.207.233.249:8080');
  });
}

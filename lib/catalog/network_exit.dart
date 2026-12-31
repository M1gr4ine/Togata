final _loopback = RegExp(r'^127(?:\.(?:0|[1-9][0-9]{0,2})){3}$');
final _port = RegExp(r'^[1-9][0-9]{0,4}$');

String normalizeNetworkProxy(String input) {
  final parts = input.split(':');
  if (parts.length != 2 ||
      !_loopback.hasMatch(parts.first) ||
      parts.first.split('.').any((part) => int.parse(part) > 255)) {
    throw const FormatException('请填写本机回环地址和端口，如 127.0.0.1:7890，不含账号、协议或路径。');
  }
  if (!_port.hasMatch(parts.last) || int.parse(parts.last) > 65535) {
    throw const FormatException('端口须为 1 到 65535 的整数，不带前导零。');
  }
  return input;
}

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';

void main() {
  test('an answer ends where its head says, not when the socket closes', () {
    int? length(String received) => answerLength(latin1.encode(received), 99);

    expect(length(' OK\r\nContent-Length: 5\r\n'), isNull);
    const String head = ' OK\r\nServer: a\r\ncontent-length: 5\r\n\r\n';
    expect(length(head), head.length + 5);
    expect(length('${head}hello'), head.length + 5);
    // Unsaid: until it closes. What a body says does not count.
    expect(length(' OK\r\n\r\ncontent-length: 5\r\n\r\n'), 99);
  });
}

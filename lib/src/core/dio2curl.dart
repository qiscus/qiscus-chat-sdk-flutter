part of qiscus_chat_sdk.core;

// A simple utility function to dump `curl` from "Dio" requests
String dio2curl(RequestOptions requestOption) {
  var curl = 'curl --request ${requestOption.method}';

  if (requestOption.path.startsWith('http')) {
    curl += ' \'${requestOption.path}';
  } else {
    // Add PATH + REQUEST_METHOD
    curl += ' \'${requestOption.baseUrl}${requestOption.path}';
  }

  if (requestOption.queryParameters.isNotEmpty) {
    var qp = <String>[];
    for (var entry in requestOption.queryParameters.entries) {
      if (entry.value is List) {
        for (var item in entry.value) {
          qp.add('${entry.key}[]=$item');
        }
      } else {
        qp.add(
            '${entry.key}=${Logger.isSensitiveKey(entry.key) ? '***' : entry.value}');
      }
    }
    if (qp.isNotEmpty) {
      curl += '?';
      curl += qp.join('&');
    }
  }
  curl += '\'';

  // Include headers
  for (var key in requestOption.headers.keys) {
    final value =
        Logger.isSensitiveKey(key) ? '***' : requestOption.headers[key];
    curl += ' -H \'$key: $value\'';
  }

  // Include data if there is data
  if (requestOption.data != null &&
      (requestOption.data is Map && (requestOption.data as Map).isNotEmpty)) {
    curl += ' --data-binary \'${Logger.redactValue(requestOption.data)}\'';
  }

  // curl += ' --insecure'; //bypass https verification

  return curl;
}

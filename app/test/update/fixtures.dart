import 'dart:convert';
import 'dart:io';

/// An answer of a real Docker, recorded from a test project. `web` and `side`
/// are from Compose, `plain` and `hostnet` from `docker run`.
dynamic fixture(String name) => jsonDecode(File('test/update/fixtures/$name.json').readAsStringSync());

Map<String, dynamic> containerFixture(String name) => fixture('container_$name') as Map<String, dynamic>;
Map<String, dynamic> imageFixture(String version) => fixture('image_$version') as Map<String, dynamic>;

/// A copy that shares nothing.
Map<String, dynamic> copyOf(Map<String, dynamic> json) => jsonDecode(jsonEncode(json)) as Map<String, dynamic>;

import 'package:integration_test/integration_test_driver_extended.dart';

Future<void> main() => integrationDriver(
      writeResponseOnFailure: true,
      responseDataCallback: (data) => writeResponseData(
        data,
        destinationDirectory: 'build/markdown_flite_timing',
        testOutputFilename: 'trace',
      ),
    );

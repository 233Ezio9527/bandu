import 'dart:convert';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/pricing.dart';
import 'package:flutter_test/flutter_test.dart';

const price = ApiPricing(
  model: 'm',
  currency: 'CNY',
  inputMicroPerMillion: 2000000,
  outputMicroPerMillion: 3000000,
);

void main() {
  test(
    'decimal prices round trip exactly and invalid prices fail explicitly',
    () {
      for (final text in ['0', '0.000001', '2.5', '9999999.999999']) {
        final parsed = ApiPricing.parsePrice(text);
        expect(ApiPricing.parsePrice(ApiPricing.formatPrice(parsed)), parsed);
      }
      for (final text in [
        '',
        '-1',
        '+1',
        '01',
        '.5',
        '1.',
        '1e2',
        'NaN',
        '0.0000001',
        '10000000',
      ]) {
        expect(
          () => ApiPricing.parsePrice(text),
          throwsFormatException,
          reason: text,
        );
      }
      expect(ApiPricing.fromJson(price.toJson()).toJson(), price.toJson());
      expect(
        () => ApiPricing.fromJson({...price.toJson(), 'currency': 'cny'}),
        throwsFormatException,
      );
      expect(
        () => ApiPricing.fromJson({
          ...price.toJson(),
          'inputMicroPerMillion': -1,
        }),
        throwsFormatException,
      );
    },
  );

  test('fixed point ranges use outward rounding without integer overflow', () {
    final amount = price.estimate(
      inputLow: 1,
      inputHigh: 2,
      outputLow: 1,
      outputHigh: 3,
    );
    expect(amount.display, '0.000005–0.000013 CNY');
    const tiny = ApiPricing(
      model: 'm',
      currency: 'USD',
      inputMicroPerMillion: 1,
      outputMicroPerMillion: 0,
    );
    expect(
      tiny
          .estimate(inputLow: 1, inputHigh: 1, outputLow: 0, outputHigh: 0)
          .display,
      '0.000000–0.000001 USD',
    );
    const large = ApiPricing(
      model: 'm',
      currency: 'CNY',
      inputMicroPerMillion: 9999999999999,
      outputMicroPerMillion: 9999999999999,
    );
    final huge = large.estimate(
      inputLow: 1000000000000,
      inputHigh: 1000000000000,
      outputLow: 1000000000000,
      outputHigh: 1000000000000,
    );
    expect(huge.lowMicro, BigInt.parse('19999999999998000000'));
    expect(huge.highMicro, huge.lowMicro);
    expect(
      () => price.estimate(
        inputLow: 2,
        inputHigh: 1,
        outputLow: 0,
        outputHigh: 1,
      ),
      throwsArgumentError,
    );
  });

  test('legacy profiles have no implied price; model overrides cannot reuse another price', () {
    const old = ApiProfile(
      id: 'p',
      name: '接口',
      baseUrl: 'https://example.invalid',
      model: 'm',
    );
    expect(old.matchingPricing, isNull);
    expect(old.toJson().containsKey('pricing'), false);
    final priced = ApiProfile.fromJson({
      ...old.toJson(),
      'pricing': price.toJson(),
    });
    expect(priced.matchingPricing, isNotNull);
    expect(priced.requestIdentity(), old.toJson());
    expect(
      ApiProfile.fromJson(jsonDecode(jsonEncode(priced.toJson()))).pricing!
          .toJson(),
      price.toJson(),
    );
    final override = ApiProfile.fromJson({
      ...priced.toJson(),
      'model': 'other',
    });
    expect(override.pricing, isNotNull);
    expect(override.matchingPricing, isNull);
  });
}

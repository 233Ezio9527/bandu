/// Optional, manually entered prices for one exact model, per million tokens.
/// Store fixed-point millionths and use BigInt for products to avoid overflow
/// and floating-point currency rounding in large-library estimates.
class ApiPricing {
  const ApiPricing({
    required this.model,
    required this.currency,
    required this.inputMicroPerMillion,
    required this.outputMicroPerMillion,
  });
  final String model, currency;
  final int inputMicroPerMillion, outputMicroPerMillion;
  static int parsePrice(String text) {
    final match = RegExp(r'^(0|[1-9][0-9]{0,6})(?:\.([0-9]{1,6}))?$')
        .firstMatch(text.trim());
    if (match == null) throw const FormatException('单价须为非负数，整数最多 7 位、小数最多 6 位');
    return int.parse(match[1]!) * 1000000 +
        int.parse((match[2] ?? '').padRight(6, '0'));
  }

  static String formatPrice(int micro) =>
      '${micro ~/ 1000000}.${(micro % 1000000).toString().padLeft(6, '0')}';
  void validate() {
    if (model.trim().isEmpty ||
        model.length > 200 ||
        !RegExp(r'^[A-Z]{3}$').hasMatch(currency) ||
        inputMicroPerMillion < 0 ||
        outputMicroPerMillion < 0 ||
        inputMicroPerMillion > 9999999999999 ||
        outputMicroPerMillion > 9999999999999) {
      throw const FormatException('请检查单价、适用模型与三位币种代码（如 CNY、USD）');
    }
  }

  Map<String, Object> toJson() => {
    'model': model,
    'currency': currency,
    'inputMicroPerMillion': inputMicroPerMillion,
    'outputMicroPerMillion': outputMicroPerMillion,
  };
  factory ApiPricing.fromJson(Map<dynamic, dynamic> json) {
    final value = ApiPricing(
      model: json['model'] as String,
      currency: json['currency'] as String,
      inputMicroPerMillion: json['inputMicroPerMillion'] as int,
      outputMicroPerMillion: json['outputMicroPerMillion'] as int,
    );
    value.validate();
    return value;
  }
  ApproximateCost estimate({
    required int inputLow,
    required int inputHigh,
    required int outputLow,
    required int outputHigh,
  }) {
    validate();
    if (inputLow < 0 ||
        outputLow < 0 ||
        inputHigh < inputLow ||
        outputHigh < outputLow) {
      throw ArgumentError('Token 估算范围无效');
    }
    final million = BigInt.from(1000000),
        input = BigInt.from(inputMicroPerMillion),
        output = BigInt.from(outputMicroPerMillion);
    final low = input * BigInt.from(inputLow) + output * BigInt.from(outputLow),
        high =
            input * BigInt.from(inputHigh) + output * BigInt.from(outputHigh);
    return ApproximateCost(
      currency,
      low ~/ million,
      (high + million - BigInt.one) ~/ million,
    );
  }
}

class ApproximateCost {
  const ApproximateCost(this.currency, this.lowMicro, this.highMicro);
  final String currency;
  final BigInt lowMicro, highMicro;
  static String _money(BigInt micro) {
    final million = BigInt.from(1000000);
    return '${micro ~/ million}.${(micro % million).toString().padLeft(6, '0')}';
  }

  String get display => lowMicro == highMicro
      ? '${_money(lowMicro)} $currency'
      : '${_money(lowMicro)}–${_money(highMicro)} $currency';
}

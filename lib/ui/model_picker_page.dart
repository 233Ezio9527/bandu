import 'package:flutter/material.dart';

import 'paper_page.dart';

import '../ai/model_list.dart';

class ModelPickerPage extends StatefulWidget {
  const ModelPickerPage({super.key, required this.models});
  final List<AvailableModel> models;
  @override
  State<ModelPickerPage> createState() => _ModelPickerPageState();
}

class _ModelPickerPageState extends State<ModelPickerPage> {
  final _query = TextEditingController();
  String _filter = '';
  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.models
        .where(
          (m) => '${m.id} ${m.name} ${m.owner}'.toLowerCase().contains(_filter),
        )
        .toList();
    return PaperPage(
      appBar: AppBar(title: const Text('选择模型')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: TextField(
              key: const ValueKey('model-search'),
              controller: _query,
              maxLength: 200,
              onChanged: (value) =>
                  setState(() => _filter = value.trim().toLowerCase()),
              decoration: const InputDecoration(
                labelText: '查找模型名称或标识',
                counterText: '',
              ),
            ),
          ),
          if (items.isEmpty)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('没有符合条件的模型，可返回手填。'),
            ),
          Expanded(
            child: ListView.builder(
              itemCount: items.length,
              itemBuilder: (context, index) {
                final model = items[index];
                return ListTile(
                  key: ValueKey('model-choice-${model.id}'),
                  title: Text(model.name.isEmpty ? model.id : model.name),
                  subtitle: Text(
                    '${model.id}${model.owner.isEmpty ? '' : ' · ${model.owner}'}',
                  ),
                  onTap: () => Navigator.pop(context, model.id),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

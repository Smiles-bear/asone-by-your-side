import 'package:azruiyoi_community/services/provider_adapters/anthropic_messages_adapter.dart';
import 'package:azruiyoi_community/services/provider_adapters/gemini_adapter.dart';
import 'package:azruiyoi_community/services/provider_adapters/model_output_contract.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const calls = <Map<String, Object?>>[
    {
      'role': 'assistant',
      'tool_calls': [
        {
          'id': 'a',
          'function': {'name': 'first', 'arguments': '{}'},
        },
        {
          'id': 'b',
          'function': {'name': 'second', 'arguments': '{}'},
        },
      ],
    },
    {'role': 'tool', 'tool_call_id': 'b', 'content': 'B'},
    {'role': 'tool', 'tool_call_id': 'a', 'content': 'A'},
  ];
  test('Claude 将同轮并行工具结果整理为一个按调用顺序排列的消息', () {
    final payload = AnthropicMessagesAdapter().textPayload('test', calls);
    final messages = payload['messages'] as List;
    expect(messages, hasLength(2));
    expect(messages.last['content'], [
      {'type': 'tool_result', 'tool_use_id': 'a', 'content': 'A'},
      {'type': 'tool_result', 'tool_use_id': 'b', 'content': 'B'},
    ]);
  });

  test('Gemini 不跨轮复用工具名称，也不把本地 ID 当成原生 ID', () {
    final payload = GeminiAdapter().textPayload('test', [
      ...calls,
      {
        'role': 'assistant',
        'tool_calls': [
          {
            'id': 'a',
            'function': {'name': 'third', 'arguments': '{}'},
          },
        ],
      },
      {'role': 'tool', 'tool_call_id': 'a', 'content': 'C'},
    ]);
    final contents = payload['contents'] as List;
    expect(contents, hasLength(4));
    final parts = contents[1]['parts'] as List;
    expect(parts.map((part) => part['functionResponse']['name']), [
      'first',
      'second',
    ]);
    expect(contents.last['parts'].single['functionResponse'], {
      'name': 'third',
      'response': {'result': 'C'},
    });
  });

  test('无法唯一配对的工具结果保留原始顺序，用户消息隔开两个批次', () {
    final payload = AnthropicMessagesAdapter().textPayload('test', [
      calls.first,
      calls[1],
      {...calls[1], 'content': 'other'},
      {'role': 'user', 'content': 'next'},
      calls.last,
    ]);
    final messages = payload['messages'] as List;
    expect(messages, hasLength(4));
    expect((messages[1]['content'] as List).map((item) => item['content']), [
      'B',
      'other',
    ]);
    expect(messages.last['content'].single['tool_use_id'], 'a');
  });

  test('Gemini 数值枚举保留数值边界，字符串常量使用字符串枚举', () {
    final payload = GeminiAdapter().outputContractPayload(
      'test',
      const [],
      const ModelOutputContract.structuredJson(
        schemaName: 'sample',
        schema: {
          'type': 'object',
          'properties': {
            'index': {
              'type': 'integer',
              'enum': [1, 3, 5],
              'minimum': 2,
            },
            'kind': {'type': 'string', 'const': 'entry'},
          },
        },
      ),
      structuredTransport: StructuredOutputTransport.geminiSchema,
    );
    final config = payload['generationConfig'] as Map;
    final properties = config['responseSchema']['properties'] as Map;
    expect(properties['index'], {
      'type': 'INTEGER',
      'minimum': 2,
      'maximum': 5,
    });
    expect(properties['kind']['enum'], ['entry']);
  });
}

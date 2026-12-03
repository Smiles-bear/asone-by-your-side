const incompleteDeepSeekHistoryExport = '暂时无法完整读取这份 DeepSeek 历史导出文件，请重新导出后重试。';
const emptyDeepSeekHistoryExport = '这份 DeepSeek 历史导出文件中没有可导入的聊天正文。';
const deepSeekHistoryScopeNotice = '按 DeepSeek 当前选中的会话分支导入，其它历史分支和思考、搜索过程不导入。';

class ImportSourceException implements Exception {
  const ImportSourceException(this.message);

  final String message;

  @override
  String toString() => message;
}

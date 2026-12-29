part of 'main.dart';

const _workspaceExamples = '''在本机管理项目和笔记，写入前会预览。可以使用完整名称或列表中的 #编号。

查看笔记　搜索笔记 图纸
新建笔记「复盘」，正文：先核对图纸
修改笔记 #1 正文为重新计算
追加笔记 #1：周五复查
把笔记 #1 改名为「二次复盘」
删除笔记 #1、#2

查看项目　搜索项目 课程
新建项目「课程展示」，描述：准备试讲
修改项目 #1 描述为本周试讲
把任务「交图纸」关联到项目「课程展示」
查看任务编号
将任务 #3、#5 移出项目 #1
删除项目 #1''';

extension WorkspaceCommands on PaceState {
  LocalAction? workspaceCommand(String input) {
    if (input == '项目和笔记帮助') return const LocalAction(_workspaceExamples);
    final command = input.replaceFirst(
      RegExp(r'^(?:请|麻烦|帮我|给我|替我|为我|我想|\s)+'),
      '',
    );
    if (command == '查看任务编号' || command == '列出任务编号')
      return _lookup(_Entity.task, '');
    final link = RegExp(
      r'^(?:把|将|关联)?任务\s*(.+?)\s*(关联到|关联至|加入|移入|分配到|移出|解除关联)\s*项目\s*(.*)$',
    ).firstMatch(command);
    if (link != null) {
      final remove = const ['移出', '解除关联'].contains(link[2]);
      final target = link[3]!.trim();
      if (!remove && target.isEmpty) return const LocalAction('请指定目标项目。');
      return _link(link[1]!, target.isEmpty ? null : target, remove: remove);
    }
    final fromProject = RegExp(
      r'^(?:给|为)?项目\s*(.+?)\s*(?:添加|关联)任务\s*(.+)$',
    ).firstMatch(command);
    if (fromProject != null) return _link(fromProject[2]!, fromProject[1]!);
    final match = RegExp(
      r'^(新建|新增|创建|添加|查看|查询|列出|显示|搜索|检索|查找|打开|删除|删掉|移除|编辑|修改|更新|重命名|追加|清空|把|将)?'
      r'(?:一下)?(?:我的|所有|全部|一个|一条|一份|个|条)?(笔记|项目)([\s\S]*)$',
    ).firstMatch(command);
    if (match == null) return null;
    final verb = match[1] ?? '';
    final isNote = match[2] == '笔记';
    final kind = isNote ? _Entity.note : _Entity.project;
    final rest = match[3]!.trim();
    // A noun prefix can be part of a calendar title. Only route a recognised
    // workspace operation with a marked selector or a matching local entity.
    final marked = RegExp(r'^[\s#＃「“"《]').hasMatch(match[3]!);
    bool accepts(String selector) {
      if (marked || selector.isEmpty) return true;
      final name = _key(_unquote(selector));
      if (!_records(kind).any((e) => _key(e[kind.name] ?? '') == name))
        return false;
      if (data.any((e) => _key(e['t'] ?? '') == _key('${kind.label}$name'))) {
        throw FormatException('也有同名日程或任务。请用${kind.label} #编号或引号明确对象。');
      }
      return true;
    }

    if (verb.isEmpty &&
        !['', '列表', '有哪些', '有哪些？'].contains(rest) &&
        !RegExp(r'^(?:[#＃「“"]|搜索|列表)').hasMatch(rest))
      return null;
    if (RegExp(
      r'密码|私钥|验证码|配对码|密钥|api[_ -]?key|bearer\s',
      caseSensitive: false,
    ).hasMatch(input)) {
      return const LocalAction('请移除凭据后再操作。');
    }
    if (input.length > 20000) return const LocalAction('输入过长，请分段操作。');
    if (['查看', '查询', '列出', '显示', '打开', ''].contains(verb)) {
      if (rest.startsWith('搜索'))
        return _lookup(kind, rest.substring(2).trim(), search: true);
      final list = const ['列表', '有哪些', '有哪些？', '全部', '所有'].contains(rest);
      if (!list && !accepts(rest)) return null;
      return _lookup(kind, list ? '' : rest);
    }
    if (['搜索', '检索', '查找'].contains(verb)) {
      if (!accepts(rest)) return null;
      return _lookup(kind, rest, search: true);
    }
    if (['删除', '移除', '删掉'].contains(verb)) {
      if (command.startsWith('${verb}所有') || command.startsWith('${verb}全部')) {
        return const LocalAction('请列出要删除的名称或 #编号，不能一键全部删除。');
      }
      if (!accepts(rest)) return null;
      return _deleteRecords(kind, rest);
    }
    if (['新建', '新增', '创建', '添加'].contains(verb)) {
      if (!marked && rest.isNotEmpty) return null;
      final boundary = RegExp(
        isNote
            ? r'(?:[，,。 \t]+(?:正文|内容)(?:是|为)?\s*[:：]?|[:：]|\r?\n)'
            : r'(?:[，,。 \t]+(?:说明|描述)(?:是|为)?\s*[:：]?|[:：]|\r?\n)',
      ).firstMatch(rest);
      final title = _unquote(
        boundary == null ? rest : rest.substring(0, boundary.start),
      );
      final text =
          boundary == null ? null : rest.substring(boundary.end).trim();
      if (title.isEmpty || title.contains('；'))
        return const LocalAction('请一次指定一个完整名称。');
      return _upsert(kind, title: title, text: text);
    }
    if (verb == '追加' && isNote) {
      final split = RegExp(r'[:：\n]').firstMatch(rest);
      if (split != null && rest.substring(split.end).trim().isNotEmpty) {
        if (!accepts(rest.substring(0, split.start))) return null;
        return _upsert(
          kind,
          selector: rest.substring(0, split.start),
          text: rest.substring(split.end).trim(),
          append: true,
        );
      }
    }
    if (verb == '清空') {
      final field = RegExp(
        isNote ? r'的?(?:正文|内容)$' : r'的?(?:描述|说明)$',
      ).firstMatch(rest);
      if (field != null) {
        if (!accepts(rest.substring(0, field.start))) return null;
        return _upsert(
          kind,
          selector: rest.substring(0, field.start),
          text: '',
        );
      }
    }
    final edit = RegExp(
      r'^(.+?)\s*(?:的)?(标题|名称|描述|说明|正文|内容)?\s*(改名为|重命名为|改为|改成|替换为|修改为|更新为|设为|为|[:：])\s*([\s\S]+)$',
    ).firstMatch(rest);
    if (edit != null) {
      final selector = edit[1]!.trim();
      final field = edit[2] ?? '';
      final value = edit[4]!.trim();
      if (field == '标题' ||
          field == '名称' ||
          verb == '重命名' ||
          edit[3]!.contains('名为')) {
        if (!accepts(selector)) return null;
        return _upsert(kind, selector: selector, title: _unquote(value));
      }
      if ((isNote ? ['正文', '内容'] : ['描述', '说明']).contains(field)) {
        if (!accepts(selector)) return null;
        return _upsert(kind, selector: selector, text: value);
      }
    }
    if (!marked) return null;
    return const LocalAction('无法确定要修改的字段。发送「项目和笔记帮助」查看示例。');
  }
}

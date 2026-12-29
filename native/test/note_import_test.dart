import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

class _Picker extends FilePicker {
  late Future<FilePickerResult?> Function() pick;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) => pick();
}

Obj _workspace(String name) => {
  ...emptyCalendar(),
  'cloud': {
    'origin': 'https://example.org',
    'username': name,
    'revision': 1,
    'digest': '0',
  },
  'notes': <String, dynamic>{
    'notes': {
      'i': 0,
      'a': 0,
      'lastId': 1,
      'docs': <Obj>[
        {
          'id': 1,
          'title': name,
          'f': 0,
          'rows': <Obj>[
            {'t': '第一段'},
            {'t': '第二段'},
          ],
        },
      ],
    },
  },
};

// Allow a workspace change or a platform failure after bytes reach disk,
// before the awaiting editor can attach them. All other IO stays real.
class _CopyProbe implements File {
  _CopyProbe(this.source, this.afterCopy);
  final File source;
  final VoidCallback afterCopy;

  @override
  String get path => source.path;

  @override
  Future<int> length() => source.length();

  @override
  Future<File> copy(String newPath) async {
    final file = await source.copy(newPath);
    afterCopy();
    return file;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final scenario in [
    'cancel',
    'empty-selection',
    'multiple-selection',
    'picker-error',
    'no-path',
    'missing-file',
    'empty-file',
    'source-removed',
    'source-truncated',
    'wrong-extension',
    'unavailable-directory',
    'blocked-directory',
    'copy-error',
    'switch-during-copy-error',
    'switch-during-picker-error',
    'switch-during-directory-error',
    'replace-during-directory',
    'switch-during-directory',
    'switch-during-copy',
    'replace-during-copy',
    'revoke-during-copy',
    'change-focus',
    'video',
    'normal',
  ]) {
    testWidgets('笔记附件导入 $scenario', (t) async {
      final dir = Directory.systemTemp.createTempSync('pace-note-import-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final media = scenario == 'video';
      final name = switch (scenario) {
        'video' => 'example.MOV',
        'wrong-extension' => 'other.txt',
        _ => 'example.WAV',
      };
      final source = File('${dir.path}/$name')
        ..writeAsStringSync('synthetic bytes');
      final folder = Directory('${dir.path}/attachments');
      final blocker = File(folder.path);
      if (scenario == 'blocked-directory') blocker.writeAsStringSync('keep');
      if (scenario == 'empty-file') source.writeAsBytesSync([]);
      final picker = _Picker();
      FilePicker.platform = picker;
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1180, 900);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(
        PaceApp(
          initial: _workspace('alice'),
          time: () => DateTime(2026, 12, 23, 9),
        ),
      );
      await t.pumpAndSettle();
      final s = t.state<PaceState>(find.byType(PaceHome));
      s.showPage(2);
      await t.pumpAndSettle();
      final dynamic note = t.state(
        find.byWidgetPredicate((w) => w.runtimeType.toString() == '_NotesPage'),
      );
      List rows() => s.notes['notes']['docs'][0]['rows'] as List;
      final success =
          scenario == 'normal' || scenario == 'change-focus' || media;
      final stale = scenario.contains('-during-');
      final onCopy =
          scenario.contains('-during-copy') || scenario == 'copy-error';
      final cancelled = scenario == 'cancel' || scenario == 'empty-selection';
      final failure = !success && !stale && !cancelled;
      var sourceBefore = source.readAsBytesSync();
      var before = jsonEncode(s.notes);
      var switched = false;
      void invalidate() {
        if (scenario.startsWith('switch-')) {
          s.publishWorkspaceForTest(_workspace('bob'), switchProfile: true);
        } else if (scenario.startsWith('revoke-')) {
          s.invalidateSessionForTest();
        } else {
          rows()[0] = <String, dynamic>{'t': '替换后的第一段'};
        }
        before = jsonEncode(s.notes);
        switched = true;
      }

      const channel = MethodChannel('plugins.flutter.io/path_provider');
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        expect(call.method, 'getApplicationSupportDirectory');
        if (scenario == 'source-removed') source.deleteSync();
        if (scenario == 'source-truncated') {
          source.writeAsStringSync('cut');
          sourceBefore = source.readAsBytesSync();
        }
        if (scenario.contains('-during-directory')) invalidate();
        if (scenario.endsWith('directory-error') ||
            scenario == 'unavailable-directory')
          return null;
        return dir.path;
      });
      // The picker may not know the size of a valid file.
      PlatformFile selected(String? path) =>
          PlatformFile(name: name, path: path, size: 0);
      picker.pick = () async {
        await Future<void>.value();
        if (scenario == 'switch-during-picker-error') invalidate();
        if (scenario == 'change-focus') note.active = 1;
        if (scenario.endsWith('picker-error')) {
          throw PlatformException(code: 'denied', message: source.path);
        }
        if (scenario == 'cancel') return null;
        if (scenario == 'empty-selection') return FilePickerResult([]);
        final file = selected(switch (scenario) {
          'no-path' => null,
          'missing-file' => '${dir.path}/vanished.wav',
          _ => source.path,
        });
        return FilePickerResult([
          file,
          if (scenario == 'multiple-selection') file,
        ]);
      };

      var copied = false;
      await t.runAsync(() async {
        final parent = Zone.current;
        Future<void> start() => note.addAttachment(media);
        final job =
            !onCopy
                ? start()
                : IOOverrides.runZoned(
                  start,
                  createFile:
                      (path) =>
                          path != source.path
                              ? parent.run(() => File(path))
                              : _CopyProbe(source, () {
                                copied = true;
                                if (stale) invalidate();
                                if (scenario.endsWith('copy-error')) {
                                  throw FileSystemException(
                                    'write failure',
                                    source.path,
                                  );
                                }
                              }),
                );
        await job.timeout(const Duration(seconds: 5));
        if (!success) expect(jsonEncode(s.notes), before);
      });
      expect(t.takeException(), isNull);
      expect(copied, onCopy);
      expect(switched, stale);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(
        find.textContaining('未添加附件'),
        failure ? findsOneWidget : findsNothing,
      );
      expect(find.textContaining(dir.path), findsNothing);
      if (scenario == 'missing-file' || scenario == 'source-removed') {
        expect(find.textContaining('重新选择'), findsOneWidget);
        expect(find.textContaining('可用空间'), findsNothing);
      }
      if (scenario == 'source-removed') {
        expect(source.existsSync(), false);
      } else {
        expect(source.readAsBytesSync(), sourceBefore);
      }
      if (scenario == 'blocked-directory') {
        expect(blocker.readAsStringSync(), 'keep');
      }
      if ((stale && !onCopy) || cancelled) expect(folder.existsSync(), false);
      final saved = folder.existsSync() ? folder.listSync() : [];
      expect(saved, hasLength(success ? 1 : 0));
      if (success) {
        expect(rows()[0]['t'], '第一段');
        expect(rows()[1]['tag'], media ? 'video' : 'audio');
        expect(rows()[1]['src'], endsWith(media ? '.mov' : '.wav'));
        expect(rows()[2]['t'], '');
        expect(rows()[3]['t'], '第二段');
        expect(File(rows()[1]['src']).readAsBytesSync(), sourceBefore);
      }
      if (scenario == 'missing-file') {
        picker.pick = () async => FilePickerResult([selected(source.path)]);
        await t.runAsync(() async => await note.addAttachment(false));
        expect(t.takeException(), isNull);
        await t.pumpAndSettle();
        expect(folder.listSync(), hasLength(1));
        expect(rows(), hasLength(4));
        expect(File(rows()[1]['src']).readAsBytesSync(), sourceBefore);
      }
      await t.pumpWidget(const SizedBox());
      expect(t.takeException(), isNull);
    });
  }
}

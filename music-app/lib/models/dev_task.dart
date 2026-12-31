// 天工坊（App 内提交需求，本机 worker 修改并上传试包）数据模型。

class DevMessage {
  const DevMessage({required this.role, required this.text});

  final String role;
  final String text;

  bool get isUser => role == 'user';

  factory DevMessage.fromJson(Map<String, dynamic> json) => DevMessage(
        role: (json['role'] ?? '').toString(),
        text: (json['text'] ?? '').toString(),
      );
}

class DevQuestion {
  const DevQuestion({
    required this.id,
    required this.kind,
    required this.text,
    this.options = const [],
  });

  final String id;
  final String kind;
  final String text;
  final List<String> options;

  bool get isPermission => kind == 'permission';
  bool get isSingle => kind == 'single';
  bool get isMulti => kind == 'multi';
  bool get isText => kind == 'text';

  factory DevQuestion.fromJson(Map<String, dynamic> json) => DevQuestion(
        id: (json['id'] ?? '').toString(),
        kind: (json['kind'] ?? '').toString(),
        text: (json['text'] ?? '').toString(),
        options: (json['options'] as List?)
                ?.map((e) => e.toString())
                .toList(growable: false) ??
            const [],
      );
}

class DevBuild {
  const DevBuild({required this.id, required this.sha256, this.size = 0});

  final String id;
  final String sha256;
  final int size;

  factory DevBuild.fromJson(Map<String, dynamic> json) => DevBuild(
        id: (json['id'] ?? '').toString(),
        sha256: (json['sha256'] ?? '').toString(),
        size: (json['size'] as num?)?.toInt() ?? 0,
      );
}

class DevTask {
  const DevTask({
    required this.id,
    required this.status,
    required this.messages,
    this.question,
    this.builds = const [],
  });

  final String id;
  final String status;
  final List<DevMessage> messages;
  final DevQuestion? question;
  final List<DevBuild> builds;

  bool get isWaiting => status == 'waiting';

  factory DevTask.fromJson(Map<String, dynamic> json) {
    final questionRaw = json['question'];
    return DevTask(
      id: (json['id'] ?? '').toString(),
      status: (json['status'] ?? '').toString(),
      messages: (json['messages'] as List?)
              ?.whereType<Map>()
              .map((e) => DevMessage.fromJson(e.cast<String, dynamic>()))
              .toList(growable: false) ??
          const [],
      question: questionRaw is Map
          ? DevQuestion.fromJson(questionRaw.cast<String, dynamic>())
          : null,
      builds: (json['builds'] as List?)
              ?.whereType<Map>()
              .map((e) => DevBuild.fromJson(e.cast<String, dynamic>()))
              .toList(growable: false) ??
          const [],
    );
  }
}

class DevTasksState {
  const DevTasksState({required this.online, required this.tasks});

  final bool online;
  final List<DevTask> tasks;

  factory DevTasksState.fromJson(Map<String, dynamic> json) => DevTasksState(
        online: json['online'] == true,
        tasks: (json['tasks'] as List?)
                ?.whereType<Map>()
                .map((e) => DevTask.fromJson(e.cast<String, dynamic>()))
                .toList(growable: false) ??
            const [],
      );
}

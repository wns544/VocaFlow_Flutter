part of 'store.dart';

const _syncReplicaKey = 'sync.v2.replica';
const _syncDailyBaseKey = 'sync.v2.dailyBaseline';
const _syncEventsKey = 'sync.v2.events';
const _syncCompletedKey = 'sync.v2.completedMembership';

extension VocaStoreSync on VocaStore {
  bool get legacySyncImported =>
      _prefs.getBool('sync.v2.imported.${_activeAccountId ?? 'local'}') == true;

  Future<void> _writeSyncCheckpoint(String uid) async {
    final state = <String, dynamic>{
      for (final key in VocaStore._accountScopedKeys)
        if (!VocaStore.settingsPreferenceKeys.contains(key) &&
            key != VocaStore._settingsVersionsKey &&
            _prefs.get(key) != null)
          key: _prefs.get(key),
      VocaStore._booksKey: await _encodeBooksForStorage(),
    };
    await writeLargeLocalValue(
      _prefs,
      'sync.v2.checkpoint.$uid',
      await compute(_encodeAccountSnapshot, {'account': uid, 'state': state}),
    );
  }

  Future<void> _restoreSyncCheckpoint(String uid) async {
    final saved = await readLargeLocalValue(_prefs, 'sync.v2.checkpoint.$uid');
    if (saved == null) return;
    final checkpoint = Map<String, dynamic>.from(jsonDecode(saved));
    final state = Map<String, dynamic>.from(checkpoint['state']);
    for (final key in VocaStore._accountScopedKeys) {
      if (VocaStore.settingsPreferenceKeys.contains(key) ||
          key == VocaStore._settingsVersionsKey ||
          !state.containsKey(key)) {
        continue;
      }
      final value = state[key];
      if (value is List) {
        await _prefs.setStringList(key, value.cast<String>());
      } else if (value is String &&
          (key == VocaStore._booksKey || isLargeLocalValueKey(key))) {
        await writeLargeLocalValue(_prefs, key, value);
      } else {
        await _setSharedPreference(key, value);
      }
    }
    await writeLargeLocalValue(
      _prefs,
      '${VocaStore._accountStatePrefix}$uid',
      jsonEncode(state),
    );
    _activeAccountId = uid;
  }

  Map<String, dynamic> _readSyncMap(String key) {
    final raw = _prefs.getString(key);
    return raw == null ? {} : Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }

  String _membership(String bookId, Iterable<int> wordIds) =>
      jsonEncode([bookId, wordIds.toList()..sort()]);

  Future<void> _rememberCompletedMembership() async {
    final memberships = _readSyncMap(_syncCompletedKey);
    for (final book in books) {
      for (final session in book.sessions(sessionSize)) {
        if ((_prefs.getStringList(VocaStore._completedKey) ?? [])
            .contains('${book.id}:${session.index}')) {
          memberships[_membership(book.id, session.words.map((w) => w.id))] =
              true;
        }
      }
    }
    await _prefs.setString(_syncCompletedKey, jsonEncode(memberships));
  }

  Future<void> _projectCompletedMembership() async {
    final memberships = _readSyncMap(_syncCompletedKey);
    await _prefs.setStringList(VocaStore._completedKey, [
      for (final book in books)
        for (final session in book.sessions(sessionSize))
          if (memberships[
                  _membership(book.id, session.words.map((w) => w.id))] ==
              true)
            '${book.id}:${session.index}',
    ]);
  }

  Future<void> _loadSyncReplica() async {
    final replica = SyncReplica(await cloudChanges.deviceId());
    final replicaStorageKey = kIsWeb
        ? '$_syncReplicaKey.${_activeAccountId ?? 'local'}'
        : _syncReplicaKey;
    var saved = await readLargeLocalValue(_prefs, replicaStorageKey);
    if (kIsWeb && saved == null) {
      // Migrate the former unscoped browser value once.
      saved = _prefs.getString(_syncReplicaKey);
      if (saved != null) {
        await writeLargeLocalValue(_prefs, replicaStorageKey, saved);
        await _prefs.remove(_syncReplicaKey);
      }
    }
    final hadSavedReplica = saved != null;
    _loadedReplicaFromDurableStore = false;
    if (hadSavedReplica) {
      replica.merge(Map<String, dynamic>.from(jsonDecode(saved)));
      replica.acceptView(replica.values);
      _loadedReplicaFromDurableStore = true;
    }
    if (_prefs.getString(_syncDailyBaseKey) == null) {
      await _prefs.setString(_syncDailyBaseKey,
          jsonEncode(dailyStudyStats.map((k, v) => MapEntry(k, v.toJson()))));
    }
    await _rememberCompletedMembership();
    _replica = replica;
    if (hadSavedReplica) {
      // A card may have been saved locally just before interruption. Recover
      // that difference without needing a disk write for every card tap.
      replica.capture(_syncValues());
    } else {
      replica.seed(_syncValues());
    }
    // A pre-migration snapshot is immutable and scoped to the adopted account.
    final backupKey = 'sync.v2.beforeMigration.${_activeAccountId ?? 'local'}';
    if (kIsWeb) {
      // SharedPreferences uses the browser's small localStorage quota. This
      // snapshot duplicates every book and can exceed that quota before the
      // app opens. It is not read by the app and Firebase already provides the
      // durable web recovery source, so never let this optional copy block web
      // startup. Remove an older copy to reclaim space for live state.
      if (_prefs.containsKey(backupKey)) await _prefs.remove(backupKey);
    } else if (await readLargeLocalValue(_prefs, backupKey) == null) {
      await writeLargeLocalValue(_prefs, backupKey, jsonEncode(toBackupJson()));
    }
    await writeLargeLocalValue(
      _prefs,
      replicaStorageKey,
      jsonEncode(replica.toJson()),
    );
  }

  Map<String, dynamic> _wordState(Word word) => {
        'state': word.state.name,
        'correctCount': word.correctCount,
        'wrongCount': word.wrongCount,
        'lastStudiedAt': word.lastStudiedAt?.toIso8601String(),
        'lastWrongAt': word.lastWrongAt?.toIso8601String(),
      };

  Map<String, dynamic> _syncValues() {
    final state = toLearningStateJson();
    return {
      // Removing card content must not erase its independent learning history.
      for (final entry in _replica?.records.entries ??
          <MapEntry<String, Map<String, dynamic>>>[])
        if (entry.key.startsWith('word/') || entry.key.startsWith('favorite/'))
          entry.key: entry.value['value'],
      'bookOrder': books.map((b) => b.id).toList(),
      for (final raw
          in jsonDecode(_prefs.getString('wordRelations.v1') ?? '[]') as List)
        'relation/${raw['id']}': raw,
      for (final raw
          in jsonDecode(_prefs.getString('pronunciationSelections.v1') ?? '[]')
              as List)
        'pronunciation/${raw['bookId']}/${raw['wordId']}': raw,
      for (final book in books) ...{
        'bookFavorite/${book.id}': book.isFavorite,
        for (final word in book.words) ...{
          'word/${book.id}/${word.id}': _wordState(word),
          'favorite/${book.id}/${word.id}': word.isFavorite,
        },
      },
      for (final entry in activeStudies.entries)
        'session/${entry.key}': {
          'active': {...entry.value.toJson(), 'revealed': false},
          // Preserve the branch's touched card states alongside its queue.
          'words': {
            if ((entry.value.progress['schema'] as num? ?? 0) < 1)
              for (final decision in entry.value.undoHistory)
                for (final book in books.where(
                    (b) => b.id == (decision.bookId ?? entry.value.bookId)))
                  for (final word
                      in book.words.where((w) => w.id == decision.wordId))
                    'word/${book.id}/${word.id}': _wordState(word),
          },
        },
      for (final entry in _readSyncMap(_syncCompletedKey).entries)
        'completed/${entry.key}': entry.value,
      for (final entry in coursePasses.entries)
        'passes/${entry.key}': entry.value,
      for (final entry in _readSyncMap(_syncDailyBaseKey).entries)
        'dailyBase/${entry.key}': entry.value,
      for (final entry in _readSyncMap(_syncEventsKey).entries)
        'event/${entry.key}': entry.value,
      for (final entry in resetMarkers.entries)
        'reset/${entry.key}': entry.value.toIso8601String(),
      for (final event in state['studyEventLog'] as List)
        'log/${event['id']}': event,
    };
  }

  Future<void> _captureSyncReplica() {
    if (_applyingReplica) return Future<void>.value();
    final task = _syncWork.then((_) async {
      final replica = _replica;
      if (replica == null) return;
      final captureTime = Stopwatch()..start();
      final values = _syncValues();
      final buildMs = captureTime.elapsedMilliseconds;
      final changed = replica.capture(values);
      final compareMs = captureTime.elapsedMilliseconds - buildMs;
      if (buildMs >= 16 || compareMs >= 16) {
        debugPrint('VocaPerf syncCapture build=${buildMs}ms '
            'compare=${compareMs}ms values=${values.length} changed=$changed');
        unawaited(
            cloudChanges.recordDiagnostic('sync_replica_capture_timing', data: {
          'buildMs': buildMs,
          'compareMs': compareMs,
          'valueCount': values.length,
          'changed': changed,
        }));
      }
    });
    _syncWork = task.catchError((Object _) {});
    return task;
  }

  Future<Map<String, dynamic>> syncV2Snapshot() => runLocalMutation(() async {
        // Per-card status deltas and the active-study snapshot are already
        // durable before this point. Do not flush the full book file or make
        // an account recovery copy on the network path; the upload captures
        // the current in-memory card states, and the deltas restore them after
        // a crash until the ordinary 20-card/30-second book flush.
        await _captureSyncReplica();
        final key = kIsWeb
            ? '$_syncReplicaKey.${_activeAccountId ?? 'local'}'
            : _syncReplicaKey;
        final encoded = jsonEncode(_replica!.toJson());
        await writeLargeLocalValue(_prefs, key, encoded);
        return jsonDecode(encoded) as Map<String, dynamic>;
      });

  /// The legacy merge is used only once, before any version-2 remote merge.
  Future<void> importLegacyForSyncV2(
      List<Map<String, dynamic>> snapshots) async {
    final marker = 'sync.v2.imported.${_activeAccountId ?? 'local'}';
    if (_prefs.getBool(marker) == true) return;
    final before = await syncV2Snapshot();
    await writeLargeLocalValue(_prefs, '$marker.backup', jsonEncode(snapshots));
    await applyLearningStateSnapshots(snapshots);
    await _rememberCompletedMembership();
    // Legacy totals are a baseline; new event deltas remain separate.
    final base = _readSyncMap(_syncDailyBaseKey);
    for (final snapshot in snapshots) {
      final stats = snapshot['dailyStudyStats'];
      if (stats is! Map) continue;
      for (final entry in stats.entries) {
        final day = Map<String, dynamic>.from(base[entry.key] as Map? ?? {});
        for (final count in (entry.value as Map).entries) {
          final n = (count.value as num).toInt();
          if (n > ((day[count.key] as num?)?.toInt() ?? 0))
            day[count.key.toString()] = n;
        }
        base[entry.key.toString()] = day;
      }
    }
    await _prefs.setString(_syncDailyBaseKey, jsonEncode(base));
    final migrated = SyncReplica(_replica!.deviceId)..seed(_syncValues());
    // Explicit new edits outrank imported legacy records.
    migrated.merge({
      ...before,
      'records': {
        for (final entry in (before['records'] as Map).entries)
          if ((entry.value['clock'] as num) > 0) entry.key: entry.value,
      }
    });
    _replica = migrated;
    await _applyReplicaValues();
    await _prefs.setBool(marker, true);
    await _captureSyncReplica();
  }

  Future<void> applySyncV2(Iterable<Map<String, dynamic>> snapshots) async {
    await beforeRemoteApply?.call();
    await runLocalMutation(() => _applySyncV2Locked(snapshots));
  }

  Future<void> _applySyncV2Locked(
      Iterable<Map<String, dynamic>> snapshots) async {
    final applyTime = Stopwatch()..start();
    await _captureSyncReplica();
    final captureMs = applyTime.elapsedMilliseconds;
    final task = _syncWork.then((_) async {
      _applyingReplica = true;
      try {
        final mergeTime = Stopwatch()..start();
        final mergeInput = {
          'local': _replica!.toJson(),
          'remote': snapshots.toList(),
        };
        // Widget tests run with a fake async clock that cannot await a real
        // isolate. Production native builds keep this costly merge off the UI.
        final mergeResult = kIsWeb
            ? await SyncReplica.mergeEnvelopesResponsive(mergeInput)
            : kDebugMode
                ? SyncReplica.mergeEnvelopesWithStatus(mergeInput)
                : await compute(
                    SyncReplica.mergeEnvelopesWithStatus, mergeInput);
        final projectionChanged = mergeResult['projectionChanged'] == true;
        final merged =
            Map<String, dynamic>.from(mergeResult['snapshot'] as Map);
        _replica = SyncReplica.fromJson(merged);
        final mergeMs = mergeTime.elapsedMilliseconds;
        final valueApplyTime = Stopwatch()..start();
        if (projectionChanged) await _applyReplicaValues();
        final applyMs = valueApplyTime.elapsedMilliseconds;
        if (captureMs >= 16 || mergeMs >= 16 || applyMs >= 16) {
          debugPrint('VocaPerf syncApply capture=${captureMs}ms '
              'merge=${mergeMs}ms apply=${applyMs}ms '
              'projectionChanged=$projectionChanged '
              'records=${_replica!.records.length}');
          unawaited(
              cloudChanges.recordDiagnostic('sync_replica_apply_timing', data: {
            'captureMs': captureMs,
            'mergeMs': mergeMs,
            'applyMs': applyMs,
            'projectionChanged': projectionChanged,
            'recordCount': _replica!.records.length,
          }));
        }
        final key = kIsWeb
            ? '$_syncReplicaKey.${_activeAccountId ?? 'local'}'
            : _syncReplicaKey;
        await writeLargeLocalValue(
          _prefs,
          key,
          jsonEncode(_replica!.toJson()),
        );
        // The merged values and replica have been written to their live
        // durable keys. The complete account snapshot is refreshed when the
        // account is switched, so don't serialize the entire library again
        // in the middle of a cloud merge.
      } finally {
        _applyingReplica = false;
      }
      learningStateRevision.value++;
    });
    _syncWork = task.catchError((Object _) {});
    return task;
  }

  Future<void> _setSharedPreference(String key, dynamic value) async {
    if (value == null) {
      if (isLargeLocalValueKey(key)) {
        await removeLargeLocalValue(_prefs, key);
      } else {
        await _prefs.remove(key);
      }
    } else if (value is bool) {
      await _prefs.setBool(key, value);
    } else if (value is int) {
      await _prefs.setInt(key, value);
    } else if (value is num) {
      await _prefs.setDouble(key, value.toDouble());
    } else if (value is String) {
      if (isLargeLocalValueKey(key)) {
        await writeLargeLocalValue(_prefs, key, value);
      } else {
        await _prefs.setString(key, value);
      }
    } else if (value is List) {
      await _prefs.setStringList(key, value.cast<String>());
    }
  }

  void _applyWordState(Word word, Map raw) {
    word.state = StudyState.values.firstWhere((s) => s.name == raw['state'],
        orElse: () => StudyState.fresh);
    word.correctCount = (raw['correctCount'] as num?)?.toInt() ?? 0;
    word.wrongCount = (raw['wrongCount'] as num?)?.toInt() ?? 0;
    word.lastStudiedAt = DateTime.tryParse('${raw['lastStudiedAt']}');
    word.lastWrongAt = DateTime.tryParse('${raw['lastWrongAt']}');
  }

  bool _applyWordStateIfChanged(Word word, Map raw) {
    final state = StudyState.values.firstWhere(
        (value) => value.name == raw['state'],
        orElse: () => StudyState.fresh);
    final correctCount = (raw['correctCount'] as num?)?.toInt() ?? 0;
    final wrongCount = (raw['wrongCount'] as num?)?.toInt() ?? 0;
    final lastStudiedText = raw['lastStudiedAt']?.toString();
    final lastWrongText = raw['lastWrongAt']?.toString();
    final lastStudiedAt = lastStudiedText == word.lastStudiedAt?.toIso8601String()
        ? word.lastStudiedAt
        : DateTime.tryParse('$lastStudiedText');
    final lastWrongAt = lastWrongText == word.lastWrongAt?.toIso8601String()
        ? word.lastWrongAt
        : DateTime.tryParse('$lastWrongText');
    if (word.state == state &&
        word.correctCount == correctCount &&
        word.wrongCount == wrongCount &&
        word.lastStudiedAt == lastStudiedAt &&
        word.lastWrongAt == lastWrongAt) {
      return false;
    }
    word.state = state;
    word.correctCount = correctCount;
    word.wrongCount = wrongCount;
    word.lastStudiedAt = lastStudiedAt;
    word.lastWrongAt = lastWrongAt;
    return true;
  }

  void _restoreDownloadedCardLearning(Word word, String bookId) {
    final replica = _replica;
    if (replica == null) return;
    final key = 'word/$bookId/${word.id}';
    final reset = replica.records['reset/all'];
    Map<String, dynamic>? newest = replica.records[key];
    if (newest != null &&
        reset != null &&
        SyncReplica.compare(newest, reset) < 0) {
      newest = null;
    }
    for (final entry in replica.records.entries) {
      if (!entry.key.startsWith('session/') ||
          entry.value['value'] is! Map ||
          (reset != null && SyncReplica.compare(entry.value, reset) < 0))
        continue;
      final words = (entry.value['value'] as Map)['words'];
      final active = (entry.value['value'] as Map)['active'];
      if (active is Map &&
          active['progress'] is Map &&
          active['progress']['schema'] == 1) continue;
      if (words is Map &&
          words[key] is Map &&
          (newest == null || SyncReplica.compare(entry.value, newest) > 0)) {
        newest = {...entry.value, 'value': words[key]};
      }
    }
    if (newest?['value'] is Map) _applyWordState(word, newest!['value'] as Map);
  }

  Future<void> _applyReplicaValues() async {
    final totalWatch = Stopwatch()..start();
    final phaseWatch = Stopwatch()..start();
    final phaseMs = <String, int>{};
    void finishPhase(String name) {
      phaseMs[name] = phaseWatch.elapsedMilliseconds;
      phaseWatch.reset();
    }

    final replica = _replica!;
    final reset = replica.records['reset/all'];
    bool live(String key) =>
        reset == null || SyncReplica.compare(replica.records[key]!, reset) >= 0;
    final values = replica.values;
    final relationJson = jsonEncode([
      for (final entry in values.entries)
        if (entry.key.startsWith('relation/') && entry.value != null)
          entry.value,
    ]);
    final pronunciationJson = jsonEncode([
      for (final entry in values.entries)
        if (entry.key.startsWith('pronunciation/') && entry.value != null)
          entry.value,
    ]);
    final relationsChanged =
        _prefs.getString('wordRelations.v1') != relationJson;
    final pronunciationChanged =
        _prefs.getString('pronunciationSelections.v1') != pronunciationJson;
    if (relationsChanged) {
      await _prefs.setString('wordRelations.v1', relationJson);
      await wordRelations.reload();
    }
    if (pronunciationChanged) {
      await _prefs.setString('pronunciationSelections.v1', pronunciationJson);
    }
    if (relationsChanged || pronunciationChanged) {
      SyncAuxiliary.revision.value++;
    }
    finishPhase('auxiliary');
    final order = values['bookOrder'];
    if (order is List) {
      final byId = {for (final b in books) b.id: b};
      books = [
        for (final id in order)
          if (byId.containsKey(id)) byId.remove(id)!,
        ...byId.values
      ];
    }
    final wordRecords = <String, Map<String, dynamic>>{
      for (final entry in replica.records.entries)
        if (entry.key.startsWith('word/') && live(entry.key))
          entry.key: entry.value,
    };
    final studies = <String, ActiveStudy>{};
    for (final entry in replica.records.entries) {
      if (!entry.key.startsWith('session/') ||
          !live(entry.key) ||
          entry.value['value'] is! Map) continue;
      final data = entry.value['value'] as Map;
      studies[entry.key.substring(8)] =
          ActiveStudy.fromJson(Map<String, dynamic>.from(data['active']));
      if ((studies[entry.key.substring(8)]!.progress['schema'] as num? ?? 0) >=
          1) continue;
      for (final word in (data['words'] as Map? ?? {}).entries) {
        final old = wordRecords[word.key];
        if (old == null || SyncReplica.compare(entry.value, old) > 0) {
          wordRecords[word.key.toString()] = {
            ...entry.value,
            'value': word.value
          };
        }
      }
    }
    finishPhase('recordMaterialization');
    final changedBooks = <String>{};
    for (final book in books) {
      var bookChanged = false;
      final bookFavorite = values['bookFavorite/${book.id}'];
      if (bookFavorite is bool && book.isFavorite != bookFavorite) {
        book.isFavorite = bookFavorite;
        bookChanged = true;
      }
      for (final word in book.words) {
        final raw = wordRecords['word/${book.id}/${word.id}']?['value'];
        var stateChanged = false;
        if (raw is Map) {
          stateChanged = _applyWordStateIfChanged(word, raw);
        } else if (reset != null) {
          stateChanged = _applyWordStateIfChanged(word, const {});
        }
        if (stateChanged) bookChanged = true;
        final favorite = values['favorite/${book.id}/${word.id}'];
        if (favorite is bool && word.isFavorite != favorite) {
          word.isFavorite = favorite;
          bookChanged = true;
        }
      }
      if (bookChanged) changedBooks.add(book.id);
    }
    finishPhase('cardProjection');
    final memberships = <String, dynamic>{};
    final passes = <String, int>{};
    final bases = <String, dynamic>{};
    final events = <String, dynamic>{};
    final logs = <StudyEventLog>[];
    for (final entry in values.entries) {
      final key = entry.key;
      if (entry.value == null || !live(key)) continue;
      if (key.startsWith('completed/'))
        memberships[key.substring(10)] = entry.value;
      if (key.startsWith('passes/'))
        passes[key.substring(7)] = (entry.value as num).toInt();
      if (key.startsWith('dailyBase/')) bases[key.substring(10)] = entry.value;
      if (key.startsWith('event/')) events[key.substring(6)] = entry.value;
      if (key.startsWith('log/'))
        logs.add(
            StudyEventLog.fromJson(Map<String, dynamic>.from(entry.value)));
    }
    await _prefs.setString(_syncCompletedKey, jsonEncode(memberships));
    await _projectCompletedMembership();
    await _prefs.setString(VocaStore._coursePassesKey, jsonEncode(passes));
    await _prefs.setString(_syncDailyBaseKey, jsonEncode(bases));
    await _prefs.setString(_syncEventsKey, jsonEncode(events));
    final totals = <String, Map<String, dynamic>>{
      for (final entry in bases.entries)
        entry.key: Map<String, dynamic>.from(entry.value),
    };
    for (final event in events.values.whereType<Map>()) {
      if (event['canceled'] == true) continue;
      final total = totals.putIfAbsent(event['date'] as String, () => {});
      for (final entry in (event['delta'] as Map).entries) {
        total[entry.key.toString()] =
            ((total[entry.key] as num?)?.toInt() ?? 0) +
                (entry.value as num).toInt();
      }
    }
    finishPhase('statisticsProjection');
    await _saveDailyStudyStats(
        totals.map((k, v) => MapEntry(k, DailyStudyStats.fromJson(v))));
    await _prefs.setStringList(VocaStore._studyDaysKey, totals.keys.toList());
    await _saveStudyEventLog(_prunedStudyEventLog(logs));
    await _saveActiveStudies(studies);
    await _saveResetMarkers({
      for (final entry in values.entries)
        if (entry.key.startsWith('reset/') && entry.value is String)
          entry.key.substring(6): DateTime.parse(entry.value),
    });
    if (changedBooks.isNotEmpty) {
      await _saveBooks(changedBookIds: changedBooks);
    }
    finishPhase('durableSave');
    replica.acceptView(_syncValues());
    wordSearch.invalidate();
    final totalMs = totalWatch.elapsedMilliseconds;
    if (totalMs >= 16 || phaseMs.values.any((value) => value >= 16)) {
      final cardCount =
          books.fold<int>(0, (sum, book) => sum + book.words.length);
      debugPrint('VocaPerf syncProjection total=${totalMs}ms '
          'phases=$phaseMs books=${books.length} cards=$cardCount '
          'records=${replica.records.length} '
          'sessions=${studies.length} events=${events.length} '
          'logs=${logs.length} changedBooks=${changedBooks.length}');
      unawaited(cloudChanges.recordDiagnostic('sync_projection_timing', data: {
        'totalMs': totalMs,
        ...phaseMs,
        'bookCount': books.length,
        'cardCount': cardCount,
        'recordCount': replica.records.length,
        'sessionCount': studies.length,
        'eventCount': events.length,
        'logCount': logs.length,
        'changedBookCount': changedBooks.length,
        'web': kIsWeb,
      }));
    }
  }

  Future<String> _appendSyncEvent(String day, Map<String, int> delta,
      {String? bookId, int? wordId, String? eventId}) async {
    final events = _readSyncMap(_syncEventsKey);
    final device = await cloudChanges.deviceId();
    final id = eventId ??
        (_decisionEventPrefix == null
            ? '$device:${DateTime.now().microsecondsSinceEpoch}:${events.length}'
            : '$_decisionEventPrefix:side:${_decisionEventSequence++}');
    events[id] = {
      'date': day,
      'delta': delta,
      'bookId': bookId,
      'wordId': wordId
    };
    await _prefs.setString(_syncEventsKey, jsonEncode(events));
    return id;
  }

  Future<void> undoWordDecision(Word word, StudyState previous,
          {String? bookId}) =>
      runLocalMutation(() => _undoWordDecision(word, previous, bookId: bookId));

  Future<void> _undoWordDecision(Word word, StudyState previous,
      {String? bookId}) async {
    if (_prefs.containsKey(_localDecisionKey)) await _recoverLocalDecision();
    final matches = books
        .where((book) =>
            (bookId == null || book.id == bookId) &&
            book.words.any((item) => item.id == word.id))
        .toList();
    if (matches.length != 1) throw StateError('되돌릴 카드를 정확히 찾을 수 없습니다.');
    bookId = matches.single.id;
    word = resolveCard(bookId, word.id)!;
    final events = _readSyncMap(_syncEventsKey);
    final keys = events.keys.where((key) {
      final event = events[key] as Map;
      return event['wordId'] == word.id &&
          event['bookId'] == bookId &&
          event['canceled'] != true;
    }).toList();
    if (keys.isNotEmpty) {
      final key = keys.last;
      final event = Map<String, dynamic>.from(events[key]);
      events[key] = {...event, 'canceled': true, 'cancels': key};
      await _prefs.setString(_syncEventsKey, jsonEncode(events));
      final stats = Map<String, DailyStudyStats>.from(dailyStudyStats);
      final day = event['date'] as String;
      final current = stats[day]?.toJson() ?? <String, dynamic>{};
      for (final delta in (event['delta'] as Map).entries) {
        current[delta.key.toString()] =
            (((current[delta.key] as num?)?.toInt() ?? 0) -
                    (delta.value as num).toInt())
                .clamp(0, 1 << 30);
      }
      stats[day] = DailyStudyStats.fromJson(current);
      await _saveDailyStudyStats(stats);
    }
    final prior = studyEventLog
        .where((e) => e.wordId == word.id && e.bookId == bookId)
        .firstOrNull;
    if (prior != null) {
      word.correctCount = prior.previousCorrectCount ?? word.correctCount;
      word.wrongCount = prior.previousWrongCount ?? word.wrongCount;
      word.lastStudiedAt = prior.previousLastStudiedAt;
      word.lastWrongAt = prior.previousLastWrongAt;
      await _saveStudyEventLog(
          studyEventLog.where((e) => e.id != prior.id).toList());
    }
    await mark(word, prior?.previousState ?? previous,
        recordAttempt: false, bookId: bookId);
    await cloudChanges.markLearningState();
  }
}

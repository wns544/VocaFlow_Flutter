/*
 * Verifies and parses immutable learning snapshots away from Flutter's UI
 * event loop. The worker returns structured data plus timings only; it never
 * writes local storage or changes study state.
 */
async function splitBookSegments(requestId, encodedBooks) {
  if (typeof encodedBooks !== 'string') {
    throw new Error('저장된 단어장 형식이 잘못되었습니다.');
  }
  let start = 0;
  while (/\s/.test(encodedBooks[start] || '')) start++;
  if (encodedBooks[start] !== '[') {
    throw new Error('저장된 단어장 배열이 잘못되었습니다.');
  }

  let objectStart = -1;
  let objectDepth = 0;
  let inString = false;
  let escaped = false;
  let afterObject = false;
  let afterComma = false;
  let count = 0;
  let closed = false;
  for (let index = start + 1; index < encodedBooks.length; index++) {
    const char = encodedBooks[index];
    if (objectStart >= 0) {
      if (inString) {
        if (escaped) escaped = false;
        else if (char === '\\') escaped = true;
        else if (char === '"') inString = false;
      } else if (char === '"') {
        inString = true;
      } else if (char === '{') {
        objectDepth++;
      } else if (char === '}') {
        objectDepth--;
        if (objectDepth === 0) {
          self.postMessage({
            requestId,
            kind: 'bookSegment',
            index: count,
            bookJson: encodedBooks.slice(objectStart, index + 1),
          });
          count++;
          objectStart = -1;
          afterObject = true;
          afterComma = false;
          // Let the browser deliver each small book to Dart between slices.
          await new Promise((resolve) => setTimeout(resolve, 0));
        }
      }
      continue;
    }

    if (/\s/.test(char)) continue;
    if (afterObject) {
      if (char === ',') {
        afterObject = false;
        afterComma = true;
        continue;
      }
      if (char === ']') {
        closed = true;
        for (let tail = index + 1; tail < encodedBooks.length; tail++) {
          if (!/\s/.test(encodedBooks[tail])) {
            throw new Error('저장된 단어장 뒤에 불필요한 데이터가 있습니다.');
          }
        }
        break;
      }
      throw new Error('저장된 단어장 요소 구분이 잘못되었습니다.');
    }

    if (char === ']') {
      if (afterComma) throw new Error('저장된 단어장 끝에 빈 요소가 있습니다.');
      closed = true;
      for (let tail = index + 1; tail < encodedBooks.length; tail++) {
        if (!/\s/.test(encodedBooks[tail])) {
          throw new Error('저장된 단어장 뒤에 불필요한 데이터가 있습니다.');
        }
      }
      break;
    }
    if (char !== '{') throw new Error('저장된 단어장 요소가 객체가 아닙니다.');
    objectStart = index;
    objectDepth = 1;
    inString = false;
    escaped = false;
    afterComma = false;
  }

  if (!closed || objectStart >= 0 || inString || objectDepth !== 0) {
    throw new Error('저장된 단어장 배열이 중간에 끝났습니다.');
  }
  self.postMessage({ requestId, kind: 'booksComplete', count });
}

self.onmessage = async (event) => {
  const {
    requestId,
    operation,
    encodedBooks,
    chunks,
    expectedCount,
    expectedLength,
    revision,
  } = event.data || {};
  if (operation === 'splitBookSegments') {
    try {
      await splitBookSegments(requestId, encodedBooks);
    } catch (error) {
      self.postMessage({
        requestId,
        kind: 'booksError',
        error: error instanceof Error ? error.message : String(error),
      });
    }
    return;
  }
  try {
    const verifyStarted = performance.now();
    if (!Array.isArray(chunks) || chunks.length !== expectedCount) {
      throw new Error('동기화 조각이 누락되었습니다.');
    }
    chunks.sort((a, b) => a.index - b.index);
    const bytes = new Uint8Array(expectedLength);
    let offset = 0;
    for (let index = 0; index < chunks.length; index++) {
      const chunk = chunks[index];
      if (chunk.index !== index || typeof chunk.data !== 'string') {
        throw new Error('동기화 조각 순서 오류');
      }
      const binary = atob(chunk.data);
      if (offset + binary.length > bytes.length) {
        throw new Error('동기화 데이터 크기 오류');
      }
      for (let byteIndex = 0; byteIndex < binary.length; byteIndex++) {
        bytes[offset + byteIndex] = binary.charCodeAt(byteIndex);
      }
      offset += binary.length;
    }
    if (offset !== expectedLength) {
      throw new Error('동기화 데이터 크기 오류');
    }
    const digest = await crypto.subtle.digest('SHA-256', bytes);
    const actualRevision = Array.from(new Uint8Array(digest), (byte) =>
      byte.toString(16).padStart(2, '0'),
    ).join('');
    if (actualRevision !== revision) {
      throw new Error('동기화 데이터 검증 실패');
    }
    const verifyMs = performance.now() - verifyStarted;
    const decodeStarted = performance.now();
    const payload = JSON.parse(
      new TextDecoder('utf-8', { fatal: true }).decode(bytes),
    );
    const decodeMs = performance.now() - decodeStarted;
    self.postMessage({
      requestId,
      ok: true,
      payload,
      bytesRead: offset,
      verifyMs,
      decodeMs,
    });
  } catch (error) {
    self.postMessage({
      requestId,
      ok: false,
      error: error instanceof Error ? error.message : String(error),
    });
  }
};

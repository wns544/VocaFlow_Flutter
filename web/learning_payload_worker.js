/*
 * Verifies and parses immutable learning snapshots away from Flutter's UI
 * event loop. The worker returns structured data plus timings only; it never
 * writes local storage or changes study state.
 */
self.onmessage = async (event) => {
  const { requestId, chunks, expectedCount, expectedLength, revision } =
    event.data || {};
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

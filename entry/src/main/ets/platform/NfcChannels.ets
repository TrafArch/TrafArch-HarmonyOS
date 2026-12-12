import { bundleManager } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { AsyncCallback } from '@kit.BasicServicesKit';
import { nfcController, tag } from '@kit.ConnectivityKit';
import { fileIo } from '@kit.CoreFileKit';
import {
  Any,
  BinaryMessenger,
  EventChannel,
  EventSink,
  MethodCall,
  MethodChannel,
  MethodResult,
  StreamHandler
} from '@ohos/flutter_ohos';

const PROBE_WINDOW_MS = 900;
const UUID_V8 = /^[0-9a-f]{8}-[0-9a-f]{4}-8[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

enum DiscoveryMode { all, octopus, nfcF, isoDep }

class SessionRange {
  first: number;
  last: number;

  constructor(value: number) {
    this.first = value;
    this.last = value;
  }
}

// Official callers use consecutive counters, so completed sessions reduce to
// a single range per scope. Overflow IDs are kept in the private cache.
class SessionIdHistory {
  private readonly scopes = new Map<string, SessionRange[]>();
  private readonly legacy = new Set<string>();
  private readonly spillPath: string;
  private spilled = false;

  constructor(cacheDir: string, uuid: string) {
    this.spillPath = cacheDir + '/trafarch-nfc-' + uuid + '.jsonl';
  }

  has(id: string): boolean {
    if (this.legacy.has(id)) return true;
    if (UUID_V8.test(id)) {
      const ranges = this.scopes.get(id.substring(0, 24));
      const value = Number.parseInt(id.substring(24), 16);
      if (ranges?.some((range: SessionRange): boolean => range.first <= value && value <= range.last)) return true;
    }
    if (!this.spilled) return false;
    const expected = JSON.stringify(id);
    const rows = fileIo.readLinesSync(this.spillPath);
    for (let row = rows.next(); !row.done; row = rows.next()) {
      if (row.value.trim() === expected) return true;
    }
    return false;
  }

  remember(id: string): void {
    if (UUID_V8.test(id)) {
      const scope = id.substring(0, 24);
      let ranges = this.scopes.get(scope);
      if (ranges === undefined && this.scopes.size < 8) {
        ranges = [];
        this.scopes.set(scope, ranges);
      }
      if (ranges !== undefined && this.addCounter(ranges, Number.parseInt(id.substring(24), 16))) return;
    }
    if (id.length <= 128 && this.legacy.size < 128) {
      this.legacy.add(id);
      return;
    }
    const mode = fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY |
      (this.spilled ? fileIo.OpenMode.APPEND : fileIo.OpenMode.TRUNC);
    const file = fileIo.openSync(this.spillPath, mode);
    try {
      const previousSize = fileIo.statSync(file.fd).size;
      try {
        let bytes = util.TextEncoder.create().encodeInto(JSON.stringify(id) + '\n').buffer;
        while (bytes.byteLength > 0) {
          const written = fileIo.writeSync(file.fd, bytes);
          if (written <= 0) throw new Error('Incomplete NFC session history');
          bytes = bytes.slice(written);
        }
      } catch (_) {
        fileIo.truncateSync(file.fd, previousSize);
        throw new Error('Could not write NFC session history');
      }
      this.spilled = true;
    } finally {
      fileIo.closeSync(file);
    }
  }

  dispose(): void {
    if (this.spilled) {
      try { fileIo.unlinkSync(this.spillPath); } catch (_) {}
    }
  }

  private addCounter(ranges: SessionRange[], value: number): boolean {
    let index = 0;
    while (index < ranges.length && ranges[index].last < value - 1) index++;
    const range = ranges[index];
    if (range !== undefined && range.first <= value + 1) {
      range.first = Math.min(range.first, value);
      range.last = Math.max(range.last, value);
      const next = ranges[index + 1];
      if (next !== undefined && next.first <= range.last + 1) {
        range.last = next.last;
        ranges.splice(index + 1, 1);
      }
      return true;
    }
    if (ranges.length >= 16) return false;
    ranges.splice(index, 0, new SessionRange(value));
    return true;
  }
}

class ScanSession {
  readonly id: string;
  readonly mode: DiscoveryMode;
  scan?: MethodResult;
  callback?: AsyncCallback<tag.TagInfo>;
  link?: tag.TagSession;
  felica = false;
  claimed = false;
  closed = false;
  deadline?: number;
  tail: Promise<void> = Promise.resolve();
  retirement?: Promise<boolean>;
  readonly exchanges = new Set<MethodResult>();

  constructor(id: string, mode: DiscoveryMode, scan: MethodResult) {
    this.id = id;
    this.mode = mode;
    this.scan = scan;
  }
}

export class NfcChannels implements StreamHandler {
  private static releaseTail: Promise<void> = Promise.resolve();
  private static readonly failedReleases = new Set<ScanSession>();
  private readonly ordinary: MethodChannel;
  private readonly octopus: MethodChannel;
  private readonly probes: MethodChannel;
  private readonly status: EventChannel;
  private readonly element: bundleManager.ElementName;
  private readonly sessions = new Map<string, ScanSession>();
  private readonly history: SessionIdHistory;
  private readonly untargetedScope: string;
  private untargetedCounter = 0;
  private statusSink?: EventSink;
  private lastStatus?: string;
  private adapterCallback?: (state: nfcController.NfcState) => void;
  private active?: ScanSession;
  private foreground = false;
  private disposed = false;

  constructor(messenger: BinaryMessenger, element: bundleManager.ElementName, cacheDir: string) {
    this.element = element;
    const uuid = util.generateRandomUUID().toLowerCase();
    this.history = new SessionIdHistory(cacheDir, uuid);
    this.untargetedScope = uuid.substring(0, 14) + '8' + uuid.substring(15, 24);
    this.ordinary = new MethodChannel(messenger, 'transit_card_analyzer/nfc');
    this.octopus = new MethodChannel(messenger, 'transit_card_analyzer/octopus_nfc');
    this.probes = new MethodChannel(messenger, 'transit_card_analyzer/nfc_probe');
    this.status = new EventChannel(messenger, 'transit_card_analyzer/nfc_status');
    this.status.setStreamHandler(this);
    this.bind(this.ordinary, false);
    this.bind(this.octopus, true);
    this.probes.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult): void => {
        if (call.method !== 'scanOnce') {
          result.notImplemented();
          return;
        }
        const id: Object | null = call.args instanceof Map ? call.argument('sessionId') : null;
        const radio: Object | null = call.args instanceof Map ? call.argument('radio') : null;
        if (typeof id !== 'string' || id.trim().length === 0 || (radio !== 'nfcF' && radio !== 'isoDep')) {
          result.error('BAD_ARGUMENT', 'NFC 探测参数无效', null);
          return;
        }
        this.scan(id, radio === 'nfcF' ? DiscoveryMode.nfcF : DiscoveryMode.isoDep, result);
      }
    });
  }

  onListen(_args: Any, events: EventSink): void {
    this.statusSink = undefined;
    this.refreshAdapterStatus();
    this.statusSink = events;
    if (this.lastStatus !== undefined) events.success(this.lastStatus);
    this.startAdapterListener();
  }

  onCancel(_args: Any): void {
    this.statusSink = undefined;
    this.stopAdapterListener();
  }

  setForeground(foreground: boolean): void {
    this.foreground = foreground;
    const session = this.active;
    if (session === undefined) return;
    if (foreground) {
      this.discoverAfterRelease(session);
    } else {
      this.retire(session);
    }
  }

  dispose(): void {
    this.disposed = true;
    this.statusSink = undefined;
    this.stopAdapterListener();
    this.sessions.forEach((session: ScanSession): void => {
      this.retire(session).then((released: boolean): void => {
        if (!released) this.retire(session);
      });
    });
    this.ordinary.setMethodCallHandler(null);
    this.octopus.setMethodCallHandler(null);
    this.probes.setMethodCallHandler(null);
    this.history.dispose();
  }

  private startAdapterListener(): void {
    if (this.adapterCallback !== undefined) return;
    try {
      const callback = (_state: nfcController.NfcState): void => {
        this.refreshAdapterStatus();
      };
      nfcController.on('nfcStateChange', callback);
      this.adapterCallback = callback;
    } catch (_) {}
  }

  private stopAdapterListener(): void {
    const callback = this.adapterCallback;
    if (callback === undefined) return;
    this.adapterCallback = undefined;
    try {
      nfcController.off('nfcStateChange', callback);
    } catch (_) {}
  }

  private refreshAdapterStatus(): void {
    let status = 'unavailable';
    try {
      if (canIUse('SystemCapability.Communication.NFC.Core') && nfcController.isNfcSupported()) {
        status = nfcController.getNfcState() === nfcController.NfcState.STATE_ON ?
          'enabled' : 'disabled';
      }
    } catch (_) {
      status = 'unavailable';
    }
    if (status === this.lastStatus) return;
    this.lastStatus = status;
    this.statusSink?.success(status);
  }

  private getFelicaReaderSupport(): boolean | null {
    try {
      if (!canIUse('SystemCapability.Communication.NFC.Tag') || !nfcController.isNfcSupported()) {
        return false;
      }
    } catch (_) {}
    // The controller reports NFC availability without listing supported tag technologies.
    return null;
  }

  private bind(channel: MethodChannel, felicaOnly: boolean): void {
    channel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult): void => {
        const method = call.method;
        if (method === 'getFelicaReaderSupport' && !felicaOnly) {
          result.success(this.getFelicaReaderSupport());
          return;
        }
        const exchange = method === 'transceive' || method === 'transceiveFelica';
        if (method !== 'scanOnce' && method !== 'stopScan' &&
          (!exchange || (felicaOnly && method === 'transceive'))) {
          result.notImplemented();
          return;
        }
        const args: Object | null = call.args;
        const map = args instanceof Map;
        if (args != null && !map && (!exchange || felicaOnly)) {
          result.error('BAD_ARGUMENT', 'NFC 参数格式错误', null);
          return;
        }
        const hasId = map && call.hasArgument('sessionId');
        const id = hasId ? call.argument('sessionId') as string : undefined;
        if ((hasId && (typeof id !== 'string' || id.trim().length === 0)) || (felicaOnly && !hasId)) {
          result.error('BAD_ARGUMENT', 'sessionId 数据格式错误', null);
          return;
        }
        if (method === 'scanOnce') {
          const scanId = id ?? (this.untargetedScope + (this.untargetedCounter++).toString(16).padStart(12, '0'));
          this.scan(scanId, felicaOnly ? DiscoveryMode.octopus : DiscoveryMode.all, result);
          return;
        }
        const session = id === undefined ? this.active : this.sessions.get(id);
        if (session === undefined) {
          try {
            if (method === 'stopScan' && (id === undefined || this.history.has(id))) {
              result.success(null);
            } else {
              result.error('STALE_SESSION', 'NFC 会话已失效', null);
            }
          } catch (_) {
            result.error('NFC_CLOSE_FAILED', '无法确认 NFC 会话是否已关闭', null);
          }
          return;
        }
        if (method === 'stopScan') {
          this.acknowledgeStop(session, result);
        } else {
          const felica = method === 'transceiveFelica';
          const bytes: Object | null = map ? call.argument(felica ? 'frame' : 'apdu') : args;
          if (bytes instanceof Uint8Array) {
            this.exchange(session, Array.from(bytes), felica, result);
          } else if (Array.isArray(bytes)) {
            const payload = bytes as number[];
            if (!payload.every((value: number): boolean => Number.isInteger(value))) {
              this.fail(result, session, 'BAD_ARGUMENT', 'NFC 数据格式错误');
              return;
            }
            this.exchange(session, payload.map((value: number): number => value & 255), felica, result);
          } else {
            this.fail(result, session, 'BAD_ARGUMENT', 'NFC 数据格式错误');
          }
        }
      }
    });
  }

  private scan(id: string, mode: DiscoveryMode, result: MethodResult): void {
    try {
      if (this.history.has(id)) {
        result.error('STALE_SESSION', 'NFC 会话 ID 不可重复使用', null);
        return;
      }
      this.history.remember(id);
    } catch (_) {
      result.error('NFC_SCAN_FAILED', '无法记录本次 NFC 会话', null);
      return;
    }
    if (this.active !== undefined) this.retire(this.active);
    const session = new ScanSession(id, mode, result);
    this.sessions.set(id, session);
    this.active = session;
    if (mode !== DiscoveryMode.all) {
      const probe = mode !== DiscoveryMode.octopus;
      session.deadline = setTimeout(() => {
        if (!this.current(session) || session.scan === undefined) return;
        if (probe) {
          session.scan.success(null);
        } else {
          const details = this.details(session);
          details.set('discoveryPhase', session.claimed ? 'connecting' : 'waiting_for_tag');
          session.scan.error('NFC_DISCOVERY_TIMEOUT', '八达通发现超时，请重新贴卡。', details);
        }
        session.scan = undefined;
        this.retire(session);
      }, probe ? PROBE_WINDOW_MS : 55000);
    }
    this.discoverAfterRelease(session);
  }

  private discoverAfterRelease(session: ScanSession): void {
    const barrier = NfcChannels.releaseTail;
    barrier.then((): void => {
      if (!this.current(session) || !this.foreground || session.callback !== undefined) return;
      if (barrier !== NfcChannels.releaseTail) {
        this.discoverAfterRelease(session);
        return;
      }
      if (NfcChannels.failedReleases.size !== 0) {
        this.failScan(session, 'NFC_CLOSE_FAILED', '前一次读卡连接未能确认释放');
        return;
      }
      try {
        if (!canIUse('SystemCapability.Communication.NFC.Tag') || !nfcController.isNfcSupported()) {
          this.failScan(session, 'NFC_UNAVAILABLE', '当前设备没有可用的 NFC');
          return;
        }
        if (!nfcController.isNfcOpen()) {
          this.failScan(session, 'NFC_DISABLED', '请先打开系统 NFC');
          return;
        }
        const felicaOnly = session.mode === DiscoveryMode.nfcF || session.mode === DiscoveryMode.octopus;
        const isoOnly = session.mode === DiscoveryMode.isoDep;
        const callback: AsyncCallback<tag.TagInfo> = (error, info): void => {
          if (!this.current(session) || !this.foreground || session.claimed) return;
          if (error?.code || !info) {
            this.failScan(session, 'NFC_SCAN_FAILED', '无法发现 NFC 标签');
            return;
          }
          if (felicaOnly && !info.technology.includes(tag.NFC_F)) return;
          if (isoOnly && !info.technology.includes(tag.ISO_DEP)) return;
          session.claimed = true;
          this.connect(session, info);
        };
        const technologies = felicaOnly ? [tag.NFC_F] : isoOnly ? [tag.NFC_A, tag.NFC_B] :
          [tag.NFC_A, tag.NFC_B, tag.NFC_F, tag.NFC_V];
        tag.on('readerMode', this.element, technologies, callback);
        session.callback = callback;
      } catch (_) {
        this.failScan(session, 'NFC_SCAN_FAILED', '无法启动前台 NFC 读卡');
      }
    });
  }

  private connect(session: ScanSession, info: tag.TagInfo): void {
    try {
      const tech = info.technology;
      const felicaOnly = session.mode === DiscoveryMode.nfcF || session.mode === DiscoveryMode.octopus;
      const isoDep = !felicaOnly && tech.includes(tag.ISO_DEP);
      const hasFelica = tech.includes(tag.NFC_F);
      session.felica = !isoDep && hasFelica;
      if (isoDep) session.link = tag.getIsoDep(info);
      if (session.felica) session.link = tag.getNfcF(info);
      session.link?.connect();
      session.link?.setTimeout(session.felica ? 3000 : 5000);
      const metadata = this.details(session);
      metadata.set('uid', this.hex(info.uid));
      const names = ['', 'NfcA', 'NfcB', 'IsoDep', 'NfcF', 'NfcV', 'Ndef', 'NdefFormatable',
        'MifareClassic', 'MifareUltralight'];
      metadata.set('technologies', tech.map((value: number): string => names[value] ?? `NFC ${value}`));
      metadata.set('isoDepConnected', isoDep);
      metadata.set('felicaConnected', session.felica);
      metadata.set('timestamp', new Date().toISOString());
      if (tech.includes(tag.NFC_A)) {
        this.readMetadata(metadata, 'atqa', () => tag.getNfcA(info).getAtqa());
        this.readMetadata(metadata, 'sak', () => [tag.getNfcA(info).getSak()]);
      }
      if (isoDep) {
        this.readMetadata(metadata, 'historicalBytes', () => tag.getIsoDep(info).getHistoricalBytes());
        this.readMetadata(metadata, 'hiLayerResponse', () => tag.getIsoDep(info).getHiLayerResponse());
        const historical = metadata.get('historicalBytes');
        if (historical !== undefined) metadata.set('ats', historical);
      }
      if (tech.includes(tag.NFC_B)) {
        this.readMetadata(metadata, 'nfcBApplicationData', () => tag.getNfcB(info).getRespAppData());
        this.readMetadata(metadata, 'nfcBProtocolInfo', () => tag.getNfcB(info).getRespProtocol());
      }
      if (hasFelica) {
        this.readMetadata(metadata, 'nfcFSystemCode', () => tag.getNfcF(info).getSystemCode());
        this.readMetadata(metadata, 'nfcFManufacturer', () => tag.getNfcF(info).getPmm());
      }
      this.clearDeadline(session);
      const reply = session.scan;
      session.scan = undefined;
      reply?.success(metadata);
    } catch (_) {
      this.failScan(session, 'NFC_SCAN_FAILED', '无法连接 NFC 标签，请重新贴卡');
    }
  }

  private exchange(session: ScanSession, bytes: number[], felica: boolean, reply: MethodResult): void {
    if (!this.current(session)) {
      this.fail(reply, session, 'STALE_SESSION', 'NFC 会话已失效');
      return;
    }
    const link = session.link;
    if (link === undefined || session.felica !== felica) {
      this.fail(reply, session, felica ? 'FELICA_NOT_CONNECTED' : 'TAG_NOT_CONNECTED', '卡片未连接');
      return;
    }
    if (bytes.length === 0 || session.exchanges.size >= 64) {
      this.fail(reply, session, bytes.length === 0 ? 'BAD_ARGUMENT' : 'NFC_BUSY',
        bytes.length === 0 ? 'NFC 数据不能为空' : 'NFC 指令队列已满');
      return;
    }
    session.exchanges.add(reply);
    session.tail = session.tail.then(async (): Promise<void> => {
      if (!this.current(session)) return;
      try {
        const response = await link.transmit(bytes);
        if (!session.exchanges.delete(reply)) return;
        if (response.length === 0) {
          this.fail(reply, session, 'TRANSCEIVE_FAILED', '卡片未返回响应');
        } else {
          reply.success(new Uint8Array(response));
        }
      } catch (_) {
        if (session.exchanges.delete(reply)) {
          this.fail(reply, session, 'TRANSCEIVE_FAILED', 'NFC 收发失败');
        }
      }
    });
  }

  private acknowledgeStop(session: ScanSession, reply: MethodResult): void {
    let waiting = true;
    const timeout = setTimeout((): void => {
      waiting = false;
      const details = this.details(session);
      details.set('closing', true);
      details.set('reason', 'close_timeout');
      reply.error('NFC_CLOSE_FAILED', 'NFC 连接仍在关闭', details);
    }, 10000);
    this.retire(session).then((released: boolean): void => {
      if (!waiting) return;
      clearTimeout(timeout);
      if (released) reply.success(null);
      else this.fail(reply, session, 'NFC_CLOSE_FAILED', '未能确认 NFC 连接关闭');
    });
  }

  private retire(session: ScanSession): Promise<boolean> {
    if (session.retirement !== undefined) return session.retirement;
    session.closed = true;
    if (this.active === session) this.active = undefined;
    this.clearDeadline(session);
    const scan = session.scan;
    session.scan = undefined;
    if (scan !== undefined) this.fail(scan, session, 'NFC_STOPPED', '扫描已停止');
    session.exchanges.forEach((reply: MethodResult): void => {
      this.fail(reply, session, 'NFC_STOPPED', '扫描已停止');
    });
    session.exchanges.clear();
    const retirement = NfcChannels.releaseTail.then(async (): Promise<boolean> => {
      if (session.callback !== undefined) {
        try {
          tag.off('readerMode', this.element, session.callback);
          session.callback = undefined;
        } catch (_) {}
      }
      await session.tail.catch(() => {});
      if (session.link !== undefined) {
        const link = session.link;
        try {
          link.resetConnection();
          session.link = undefined;
        } catch (_) {
          try {
            if (!link.isConnected()) session.link = undefined;
          } catch (_) {}
        }
      }
      const released = session.link === undefined && session.callback === undefined;
      if (released) {
        NfcChannels.failedReleases.delete(session);
        this.sessions.delete(session.id);
      } else {
        NfcChannels.failedReleases.add(session);
        // Keep the failed resources for another stop of the captured ID.
        session.retirement = undefined;
      }
      return released;
    });
    session.retirement = retirement;
    NfcChannels.releaseTail = retirement.then(() => {});
    return retirement;
  }

  private current(session: ScanSession): boolean {
    return !this.disposed && !session.closed && this.active === session;
  }

  private clearDeadline(session: ScanSession): void {
    if (session.deadline === undefined) return;
    clearTimeout(session.deadline);
    session.deadline = undefined;
  }

  private details(session: ScanSession): Map<string, Object> {
    const details = new Map<string, Object>();
    details.set('sessionId', session.id);
    return details;
  }

  private fail(reply: MethodResult, session: ScanSession, code: string, message: string): void {
    reply.error(code, message, this.details(session));
  }

  private failScan(session: ScanSession, code: string, message: string): void {
    const reply = session.scan;
    session.scan = undefined;
    if (reply !== undefined) this.fail(reply, session, code, message);
    this.retire(session);
  }

  private hex(bytes: number[]): string {
    return bytes.map((value: number): string => (value & 255).toString(16).toUpperCase().padStart(2, '0')).join(' ');
  }

  private readMetadata(metadata: Map<string, Object>, name: string, read: () => number[]): void {
    try {
      const bytes = read();
      if (bytes.length > 0) metadata.set(name, this.hex(bytes));
    } catch (_) {}
  }
}

/**
 * 订阅/配置管理:
 *  - profiles/ 目录存放各订阅 {uid}.yaml
 *  - profiles.json 存放元数据 {current, items}
 *  - runtime/ 为内核工作目录(-d),含合成后的 config.yaml
 * 合成规则(参考桌面版 enhance 链的简化版):
 *  以订阅为 base,覆盖控制器/secret/端口/模式/日志/ipv6/TUN 等应用权威字段
 */
import { Context } from '@kit.AbilityKit';
import fs from '@ohos.file.fs';
import http from '@ohos.net.http';
import { util } from '@kit.ArkTS';
import { Log } from './Log';
import { Yaml } from './Yaml';
import { ProfileExtra, ProfileItem, ProfileType, ProfilesMeta, VergeConfig } from '../model/AppTypes';

const DEFAULT_UA = 'clash.meta';
const PROFILES_DIR = 'profiles';
const RUNTIME_DIR = 'runtime';

export class ProfileManager {
  private filesDir: string = '';
  private meta: ProfilesMeta = { current: '', items: [] };

  init(context: Context): void {
    this.filesDir = context.filesDir;
    this.ensureDir(this.filesDir);
    this.ensureDir(this.profilesPath());
    this.ensureDir(this.runtimePath());
    this.loadMeta();
  }

  // ---------- 路径 ----------

  profilesPath(): string {
    return `${this.filesDir}/${PROFILES_DIR}`;
  }

  runtimePath(): string {
    return `${this.filesDir}/${RUNTIME_DIR}`;
  }

  runtimeConfigPath(): string {
    return `${this.runtimePath()}/config.yaml`;
  }

  profileFile(item: ProfileItem): string {
    return `${this.profilesPath()}/${item.file}`;
  }

  private metaPath(): string {
    return `${this.filesDir}/profiles.json`;
  }

  private ensureDir(path: string): void {
    if (!fs.accessSync(path)) {
      fs.mkdirSync(path, true);
    }
  }

  // ---------- 元数据 ----------

  getMeta(): ProfilesMeta {
    return this.meta;
  }

  currentItem(): ProfileItem | undefined {
    for (const it of this.meta.items) {
      if (it.uid === this.meta.current) {
        return it;
      }
    }
    return undefined;
  }

  private loadMeta(): void {
    try {
      if (fs.accessSync(this.metaPath())) {
        const text = fs.readTextSync(this.metaPath());
        const m = JSON.parse(text) as ProfilesMeta;
        this.meta = {
          current: m.current ?? '',
          items: m.items ?? []
        };
      }
    } catch (e) {
      Log.error('Profiles', `loadMeta failed: ${JSON.stringify(e)}`);
      this.meta = { current: '', items: [] };
    }
  }

  private saveMeta(): void {
    const text = JSON.stringify(this.meta);
    const f = fs.openSync(this.metaPath(), fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
    fs.writeSync(f.fd, text);
    fs.closeSync(f);
  }

  // ---------- 导入 ----------

  /**
   * 从 URL 导入订阅(下载 + 校验 + 落盘)
   * @returns 新建的 ProfileItem
   */
  async importFromUrl(url: string, name: string, userAgent?: string): Promise<ProfileItem> {
    const res = await this.download(url, userAgent);
    const uid = `R${util.generateRandomUUID(false).replace(/-/g, '').slice(0, 8)}`;
    const displayName = name.length > 0 ? name :
      (res.fileName.length > 0 ? res.fileName : `订阅 ${this.meta.items.length + 1}`);
    const item: ProfileItem = {
      uid: uid,
      type: 'remote',
      name: displayName,
      file: `${uid}.yaml`,
      url: url,
      updated: Math.floor(Date.now() / 1000),
      extra: res.extra,
      updateInterval: 0
    };
    this.validateAndSave(item, res.text);
    return item;
  }

  /**
   * 从文本导入(本地/粘贴)
   */
  importFromText(text: string, name: string): ProfileItem {
    const uid = `L${util.generateRandomUUID(false).replace(/-/g, '').slice(0, 8)}`;
    const item: ProfileItem = {
      uid: uid,
      type: 'local',
      name: name.length > 0 ? name : `本地配置 ${this.meta.items.length + 1}`,
      file: `${uid}.yaml`,
      url: '',
      updated: Math.floor(Date.now() / 1000),
      extra: { upload: 0, download: 0, total: 0, expire: 0 },
      updateInterval: 0
    };
    this.validateAndSave(item, text);
    return item;
  }

  /** 校验必须含 proxies / proxy-providers,然后登记 */
  private validateAndSave(item: ProfileItem, text: string): void {
    const cfg = Yaml.parse(text);
    const hasProxies = cfg['proxies'] !== undefined || cfg['proxy-providers'] !== undefined;
    if (!hasProxies) {
      throw new Error('订阅内容无效:未找到 proxies 或 proxy-providers 字段');
    }
    const path = this.profileFile(item);
    const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
    fs.writeSync(f.fd, text);
    fs.closeSync(f);
    const first = this.meta.items.length === 0;
    this.meta.items.push(item);
    if (first) {
      this.meta.current = item.uid;
    }
    this.saveMeta();
  }

  /**
   * 下载订阅。解析 subscription-userinfo 头与文件名
   */
  private async download(url: string, userAgent?: string): Promise<DownloadResult> {
    const inst = http.createHttp();
    try {
      const header: Record<string, string> = {
        'User-Agent': userAgent && userAgent.length > 0 ? userAgent : DEFAULT_UA
      };
      const resp = await inst.request(url, {
        method: http.RequestMethod.GET,
        header: header,
        connectTimeout: 15000,
        readTimeout: 30000,
        expectDataType: http.HttpDataType.STRING
      });
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        throw new Error(`订阅下载失败 HTTP ${resp.responseCode}`);
      }
      let text = (resp.result as string) ?? '';
      if (text.charCodeAt(0) === 0xFEFF) {
        text = text.slice(1);
      }
      const extra = this.parseUserInfo(resp.header);
      const fileName = this.parseFileName(resp.header);      return { text: text, extra: extra, fileName: fileName };
    } finally {
      inst.destroy();
    }
  }

  /** subscription-userinfo: upload=..; download=..; total=..; expire=.. */
  private parseUserInfo(header: Object): ProfileExtra {
    const extra: ProfileExtra = { upload: 0, download: 0, total: 0, expire: 0 };
    const h = header as Record<string, string>;
    let raw = '';
    const keys = Object.keys(h);
    for (const k of keys) {
      const lk = k.toLowerCase();
      if (lk === 'subscription-userinfo' || lk.endsWith('subscription-userinfo')) {
        raw = h[k];
        break;
      }
    }
    if (raw.length === 0) {
      return extra;
    }
    const parts = raw.split(';');
    for (const p of parts) {
      const kv = p.split('=');
      if (kv.length !== 2) {
        continue;
      }
      const key = kv[0].trim();
      const val = Number(kv[1].trim());
      if (Number.isNaN(val)) {
        continue;
      }
      if (key === 'upload') {
        extra.upload = val;
      } else if (key === 'download') {
        extra.download = val;
      } else if (key === 'total') {
        extra.total = val;
      } else if (key === 'expire') {
        extra.expire = val;
      }
    }
    return extra;
  }

  private parseFileName(header: Object): string {
    const h = header as Record<string, string>;
    let raw = '';
    const keys = Object.keys(h);
    for (const k of keys) {
      if (k.toLowerCase() === 'content-disposition') {
        raw = h[k];
        break;
      }
    }
    const m = raw.match(/filename\*?=(?:UTF-8'')?"?([^";]+)"?/);
    if (m && m.length > 1) {
      return m[1];
    }
    return '';
  }

  // ---------- 更新 ----------

  async updateItem(item: ProfileItem): Promise<void> {
    if (item.type !== 'remote' || item.url.length === 0) {
      throw new Error('本地配置不支持在线更新');
    }
    const res = await this.download(item.url, item.userAgent);
    const cfg = Yaml.parse(res.text);
    if (cfg['proxies'] === undefined && cfg['proxy-providers'] === undefined) {
      throw new Error('订阅更新失败:内容无效');
    }
    // 异步写入期间仍可读取旧配置，关闭后再原子替换。
    const path: string = this.profileFile(item);
    const temp: string = `${path}.${util.generateRandomUUID(false)}.tmp`;
    const f: fs.File = await fs.open(temp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY);
    try {
      let writeSucceeded: boolean = false;
      try {
        await fs.write(f.fd, res.text);
        writeSucceeded = true;
      } finally {
        try {
          await fs.close(f);
        } catch (closeError) {
          if (writeSucceeded) {
            throw closeError as Error;
          }
        }
      }
      if (!this.findByUid(item.uid)) {
        throw new Error('订阅不存在');
      }
      fs.renameSync(temp, path);
    } catch (e) {
      try {
        await fs.unlink(temp);
      } catch (cleanupError) {
        Log.warn('Profiles', `remove temp file failed: ${JSON.stringify(cleanupError)}`);
      }
      throw e as Error;
    }
    item.updated = Math.floor(Date.now() / 1000);
    item.extra = res.extra;
    this.saveMeta();
  }

  // ---------- 管理 ----------

  activate(uid: string): void {
    let found = false;
    for (const it of this.meta.items) {
      if (it.uid === uid) {
        found = true;
        break;
      }
    }
    if (!found) {
      throw new Error('订阅不存在');
    }
    this.meta.current = uid;
    this.saveMeta();
  }

  remove(uid: string): void {
    const idx = this.meta.items.findIndex((it: ProfileItem) => it.uid === uid);
    if (idx < 0) {
      return;
    }
    const item = this.meta.items[idx];
    try {
      if (fs.accessSync(this.profileFile(item))) {
        fs.unlinkSync(this.profileFile(item));
      }
    } catch (e) {
      Log.warn('Profiles', `remove file failed: ${JSON.stringify(e)}`);
    }
    this.meta.items.splice(idx, 1);
    if (this.meta.current === uid) {
      this.meta.current = this.meta.items.length > 0 ? this.meta.items[0].uid : '';
    }
    this.saveMeta();
  }

  rename(uid: string, name: string): void {
    const item = this.findByUid(uid);
    if (item) {
      item.name = name;
      this.saveMeta();
    }
  }

  findByUid(uid: string): ProfileItem | undefined {
    for (const it of this.meta.items) {
      if (it.uid === uid) {
        return it;
      }
    }
    return undefined;
  }

  /** 读取订阅文件原始文本 */
  readProfileText(item: ProfileItem): string {
    return fs.readTextSync(this.profileFile(item));
  }

  /** 写回订阅文件原文(编辑器) */
  writeProfileText(item: ProfileItem, text: string): void {
    Yaml.parse(text); // 校验语法,失败抛错
    const f = fs.openSync(this.profileFile(item), fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
    fs.writeSync(f.fd, text);
    fs.closeSync(f);
  }

  // ---------- 运行时配置合成 ----------

  /** 应用权威字段覆盖时需要从订阅中剔除的键 */
  private static readonly STRIP_KEYS: string[] = [
    'port', 'socks-port', 'redir-port', 'tproxy-port', 'external-ui', 'tun'
  ];

  /**
   * 生成 runtime/config.yaml(订阅 + 应用权威字段覆盖)
   * @returns 配置文件绝对路径;无可用订阅时生成基础配置
   */
  generateRuntimeConfig(cfg: VergeConfig, tunEnabled: boolean): string {
    const item = this.currentItem();
    let src: Record<string, Object> = {};
    if (item) {
      try {
        src = Yaml.parse(this.readProfileText(item));
      } catch (e) {
        Log.error('Profiles', `parse profile failed, fallback to empty: ${JSON.stringify(e)}`);
        src = {};
      }
    }

    // 复制订阅内容,剔除与控制面冲突的键(ArkTS 无 delete,采用白名单式重建)
    const base: Record<string, Object> = {};
    const srcKeys = Object.keys(src);
    for (const k of srcKeys) {
      if (!ProfileManager.STRIP_KEYS.includes(k)) {
        base[k] = src[k];
      }
    }

    // 应用权威字段(参考桌面版控制面键保护)
    base['external-controller'] = cfg.externalController;
    base['secret'] = cfg.secret;
    base['log-level'] = cfg.logLevel;
    base['mode'] = cfg.mode;
    base['ipv6'] = cfg.ipv6;
    base['allow-lan'] = cfg.allowLan;
    base['unified-delay'] = true;
    base['mixed-port'] = cfg.mixedPort;

    if (tunEnabled) {
      const tun: Record<string, Object> = {
        'enable': true,
        'stack': 'gvisor',
        'device': 'cv_tun',
        'auto-route': false,
        'auto-detect-interface': false,
        'dns-hijack': ['any:53'] as Object
      };
      base['tun'] = tun;
    }

    // DNS 兜底:无 dns 段时注入可用默认(移动端必须劫持 DNS)
    if (base['dns'] === undefined) {
      const dns: Record<string, Object> = {
        'enable': true,
        'listen': '0.0.0.0:1053',
        'enhanced-mode': 'fake-ip',
        'fake-ip-range': '198.18.0.1/16',
        'nameserver': ['https://dns.alidns.com/dns-query', 'https://doh.pub/dns-query'] as Object,
        'default-nameserver': ['223.5.5.5', '119.29.29.29'] as Object
      };
      base['dns'] = dns;
    }

    const text = Yaml.stringify(base);
    const f = fs.openSync(this.runtimeConfigPath(), fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
    fs.writeSync(f.fd, text);
    fs.closeSync(f);
    return this.runtimeConfigPath();
  }
}

interface DownloadResult {
  text: string;
  extra: ProfileExtra;
  fileName: string;
}

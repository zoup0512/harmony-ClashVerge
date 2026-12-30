/**
 * 订阅页: URL 导入 / 本地导入 / 更新 / 激活 / 编辑 / 删除
 */
import { promptAction } from '@kit.ArkUI';
import { picker } from '@kit.CoreFileKit';
import fs from '@ohos.file.fs';
import { util } from '@kit.ArkTS';
import { router } from '@kit.ArkUI';
import { AppKernel } from '../service/AppKernel';
import { Log } from '../service/Log';
import { T } from '../common/Theme';
import { Chip } from '../components/Widgets';
import { ProfileItem } from '../model/AppTypes';

@Component
export default struct ProfilesPage {
  private kernel: AppKernel = AppKernel.getInstance();
  @StorageLink('cvActiveProfile') activeUid: string = '';
  @StorageLink('cvProxiesSeq') proxiesSeq: number = 0;
  @State items: ProfileItem[] = [];
  @State urlInput: string = '';
  @State importing: boolean = false;
  @State updatingUid: string = '';

  aboutToAppear(): void {
    this.reload();
  }

  reload(): void {
    const meta = this.kernel.profiles.getMeta();
    this.items = meta.items.slice();
    this.activeUid = meta.current;
  }

  private async importUrl(): Promise<void> {
    const url = this.urlInput.trim();
    if (!/^https?:\/\//.test(url)) {
      promptAction.showToast({ message: '请输入 http(s) 订阅链接' });
      return;
    }
    this.importing = true;
    try {
      const item = await this.kernel.profiles.importFromUrl(url, '');
      const alive = (await this.kernel.api.ping()).length > 0;
      if (alive) {
        await this.kernel.switchProfile(item.uid);
      }
      this.urlInput = '';
      this.reload();
      promptAction.showToast({ message: '导入成功' });
    } catch (e) {
      promptAction.showToast({ message: e instanceof Error ? e.message : '导入失败' });
    } finally {
      this.importing = false;
    }
  }

  private async importLocal(): Promise<void> {
    try {
      const docPicker = new picker.DocumentViewPicker();
      const uris = await docPicker.select({
        fileSuffixFilters: ['.yaml', '.yml', '.txt']
      });
      if (uris.length === 0) {
        return;
      }
      const text: string = await this.readUriText(uris[0]);
      const name = uris[0].split('/').pop() ?? 'local.yaml';
      this.kernel.profiles.importFromText(text, name.replace(/\.(yaml|yml|txt)$/i, ''));
      const alive = (await this.kernel.api.ping()).length > 0;
      if (alive) {
        await this.kernel.switchProfile(this.kernel.profiles.getMeta().current);
      }
      this.reload();
      promptAction.showToast({ message: '导入成功' });
    } catch (e) {
      promptAction.showToast({ message: e instanceof Error ? e.message : '导入失败' });
    }
  }

  private async readUriText(uri: string): Promise<string> {
    const file: fs.File = await fs.open(uri, fs.OpenMode.READ_ONLY);
    try {
      const stat: fs.Stat = await fs.stat(file.fd);
      const buf: ArrayBuffer = new ArrayBuffer(stat.size);
      await fs.read(file.fd, buf);
      const decoder = util.TextDecoder.create('utf-8');
      return decoder.decodeToString(new Uint8Array(buf));
    } finally {
      try {
        await fs.close(file);
      } catch (closeError) {
        Log.warn('Profiles', '关闭导入文件失败');
      }
    }
  }

  private async activate(item: ProfileItem): Promise<void> {
    if (item.uid === this.activeUid) {
      return;
    }
    try {
      await this.kernel.switchProfile(item.uid);
      this.activeUid = this.kernel.profiles.getMeta().current;
      this.reload();
      promptAction.showToast({ message: `已切换到 ${item.name}` });
    } catch (e) {
      promptAction.showToast({ message: e instanceof Error ? e.message : '切换失败' });
    }
  }

  private async update(item: ProfileItem): Promise<void> {
    this.updatingUid = item.uid;
    try {
      await this.kernel.profiles.updateItem(item);
      const alive = (await this.kernel.api.ping()).length > 0;
      if (alive && item.uid === this.kernel.profiles.getMeta().current) {
        await this.kernel.switchProfile(item.uid);
      }
      this.reload();
      promptAction.showToast({ message: '更新成功' });
    } catch (e) {
      promptAction.showToast({ message: e instanceof Error ? e.message : '更新失败' });
    } finally {
      this.updatingUid = '';
    }
  }

  private async updateAll(): Promise<void> {
    const items = this.items.filter((it: ProfileItem) => it.type === 'remote');
    if (items.length === 0) {
      promptAction.showToast({ message: '没有远程订阅' });
      return;
    }
    let ok = 0;
    for (const it of items) {
      try {
        await this.kernel.profiles.updateItem(it);
        ok++;
      } catch (e) {
        // 单个失败继续
      }
    }
    const alive = (await this.kernel.api.ping()).length > 0;
    if (alive) {
      await this.kernel.switchProfile(this.kernel.profiles.getMeta().current);
    }
    this.reload();
    promptAction.showToast({ message: `已更新 ${ok}/${items.length}` });
  }

  private confirmDelete(item: ProfileItem): void {
    this.kernel.profiles.remove(item.uid);
    const alive = (this.kernel.core.getStatus() === 'running');
    if (alive && this.kernel.profiles.getMeta().current.length > 0) {
      this.kernel.switchProfile(this.kernel.profiles.getMeta().current);
    }
    this.reload();
  }

  private editFile(item: ProfileItem): void {
    router.pushUrl({
      url: 'pages/ProfileEditPage',
      params: { uid: item.uid }
    });
  }

  build() {
    Column() {
      this.header()
      Scroll() {
        Column() {
          this.importCard()
          if (this.items.length === 0) {
            this.emptyView()
          } else {
            ForEach(this.items, (item: ProfileItem) => {
              this.profileCard(item)
            }, (item: ProfileItem) => item.uid + item.updated)
          }
        }
        .width('100%')
        .padding({ bottom: 24 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  header() {
    Row({ space: 8 }) {
      Text('订阅')
        .fontSize(24)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))
      Blank()
      if (this.items.length > 0) {
        Text('全部更新')
          .fontSize(13)
          .fontColor($r('app.color.primary'))
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .backgroundColor($r('app.color.primary_weak'))
          .borderRadius(8)
          .onClick(() => {
            this.updateAll();
          })
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 6 })
  }

  @Builder
  importCard() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        TextInput({ text: this.urlInput, placeholder: '输入订阅链接 https://…' })
          .fontSize(13)
          .backgroundColor($r('app.color.chip_bg'))
          .borderRadius(10)
          .height(40)
          .layoutWeight(1)
          .onChange((v: string) => {
            this.urlInput = v;
          })
        Button(this.importing ? '导入中' : '导入')
          .fontSize(13)
          .height(40)
          .backgroundColor($r('app.color.primary'))
          .onClick(() => {
            this.importUrl();
          })
      }
      .width('100%')

      Row({ space: 12 }) {
        Text('导入本地 YAML 文件')
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .onClick(() => {
            this.importLocal();
          })
        Text('|')
          .fontSize(12)
          .fontColor($r('app.color.divider'))
        Text('订阅内容保存在应用沙箱 profiles/ 目录')
          .fontSize(12)
          .fontColor($r('app.color.text_tertiary'))
      }
      .width('100%')
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor($r('app.color.card_bg'))
    .margin({ left: 12, right: 12, top: 8 })
  }

  @Builder
  emptyView() {
    Column({ space: 8 }) {
      SymbolGlyph($r('sys.symbol.doc_text'))
        .fontSize(40)
        .fontColor([$r('app.color.text_tertiary')])
      Text('暂无订阅')
        .fontSize(15)
        .fontColor($r('app.color.text_secondary'))
      Text('输入订阅链接或导入本地配置开始使用')
        .fontSize(12)
        .fontColor($r('app.color.text_tertiary'))
    }
    .width('100%')
    .padding({ top: 60 })
  }

  @Builder
  profileCard(item: ProfileItem) {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Circle({ width: 9, height: 9 })
          .fill(item.uid === this.activeUid ? $r('app.color.success') : Color.Transparent)
          .stroke(item.uid === this.activeUid ? Color.Transparent : $r('app.color.text_tertiary'))
          .strokeWidth(1)
        Column({ space: 2 }) {
          Row({ space: 6 }) {
            Text(item.name)
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (item.type === 'local') {
              Chip({ text: '本地' })
            }
          }
          if (item.url.length > 0) {
            Text(item.url)
              .fontSize(10)
              .fontColor($r('app.color.text_tertiary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.updatingUid === item.uid) {
          LoadingProgress().size(16).color($r('app.color.primary'))
        }
        // 更新
        SymbolGlyph($r('sys.symbol.arrow_clockwise'))
          .fontSize(16)
          .fontColor([$r('app.color.text_secondary')])
          .onClick(() => {
            this.update(item);
          })
        // 更多菜单
        Text('···')
          .fontSize(16)
          .fontColor($r('app.color.text_secondary'))
          .bindMenu([
            {
              value: '编辑文件',
              action: () => {
                this.editFile(item);
              }
            },
            {
              value: '重命名',
              action: () => {
                this.dialogRename(item);
              }
            },
            {
              value: '删除',
              action: () => {
                this.confirmDelete(item);
              }
            }
          ])
      }
      .width('100%')

      // 流量条
      if (item.extra.total > 0) {
        Column({ space: 4 }) {
          Progress({
            value: Math.min(((item.extra.upload + item.extra.download) / item.extra.total) * 100, 100),
            total: 100,
            type: ProgressType.Linear
          })
            .color((item.extra.upload + item.extra.download) / item.extra.total > 0.9
              ? $r('app.color.danger') : $r('app.color.primary'))
            .style({ strokeWidth: 5 })
          Row({ space: 8 }) {
            Text(`${T.fmtBytes(item.extra.upload + item.extra.download)} / ${T.fmtBytes(item.extra.total)}`)
              .fontSize(10)
              .fontColor($r('app.color.text_secondary'))
            if (item.extra.expire > 0) {
              Text(`到期 ${T.fmtDate(item.extra.expire)}`)
                .fontSize(10)
                .fontColor($r('app.color.warn'))
            }
          }
          .width('100%')
        }
        .width('100%')
      }

      Text(`${item.uid === this.activeUid ? '当前订阅 · ' : ''}更新于 ${T.fmtRelative(item.updated)}`)
        .fontSize(10)
        .fontColor($r('app.color.text_tertiary'))
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor($r('app.color.card_bg'))
    .border({
      width: item.uid === this.activeUid ? 1.2 : 0,
      color: $r('app.color.primary')
    })
    .margin({ left: 12, right: 12, top: 8 })
    .onClick(() => {
      this.activate(item);
    })
  }

  private dialogRename(item: ProfileItem): void {
    promptAction.showToast({ message: '重命名功能见编辑页' });
    this.editFile(item);
  }
}

# LongRun 布局参考 05

使用内置 image_gen 生成。两张图只展示界面设想，使用示例数据。任务卡片按状态分栏，账号卡片可拖入指定任务池。卡片上的百分比表示对应账号在各时间窗口的剩余额度。

## [守护任务](01-guard.png)

输入图为本次提供的浅灰色项目看板参考图。

```text
Use case: ui-mockup
Create one meticulously typeset, high fidelity, straight-on screenshot of the LongRun macOS desktop application in Simplified Chinese, 3:2 landscape. The attached image is the single STYLE reference. Translate the exact quiet visual language of its interior UI, proportions, color, delicate icon linework, text weights, spacing and card rhythm into an original LongRun task monitor. Fill the entire image edge-to-edge with the UI. No tablet bezel, no outer background, no perspective, no watermarks or commentary. Full uncropped window with tiny red yellow green Mac traffic lights in upper left.

Aesthetic: soft neutral light grey canvas #e3e3e3, pale grey sidebar and column wells #efefef, near-white borderless cards with generous continuous 28px corners closely stacked with 10px gutters. Restrained regular and medium weight PingFang SC / SF Pro type, deep ink black titles, legible muted grey secondary text, tidy alignment. White selected pills, small fine black outline icons, delicate pastel label pills, solid near-black actions, thin black filled progress bars on light-gray tracks. Match the refined restraint of the reference. No blue tinted background, no heavy bold type, giant header, bright charts or heavy shadows.

Left 24%: a very narrow light icon rail with an infinity loop logo near the top and a short stack of thin line icons (shield selected in a black circle with a white shield, person, stacked layers), settings and a single small circular portrait at the bottom. Beside it a light secondary sidebar. Top wordmark “LongRun”. A white pill row “全部任务” with count 6. Group heading “任务池” with plus, two rows with stack icons “夜间任务” and “日常开发”. Group heading “API 池” with plus and row “本机工具”. Section “账号” with three small realistic profile portraits and names “工作 A”, “工作 B”, “个人项目”. At bottom a single special compact rounded peach-pink-yellow gradient tile with flowing translucent glass ribbon waves like the reference’s lower left tile. Text on it “下次重置” then large “03:00” then a black pill button “查看额度  →”. Leave some breathing room between sections.

Main workspace 76%: top row left medium heading “守护任务” followed by two line-icon view tabs “列表” and “看板” (看板 selected in a white capsule), far right white pill window icon “打开任务窗口”. Second row long rounded pale search field magnifier “搜索任务”, compact “筛选” with funnel and black pill “＋ 守护对话”. Below, THREE equal-width softly rounded light grey board columns with colored dot, title, right-aligned count. Show EXACTLY two complete cards in each, 6 total, laid out like the reference, with staggered heights, breathing room, beautifully balanced to fill the window. Each card has a compact pastel pool label top left, three horizontal dots top right, distinct black project name then smaller grey task subtitle. Tiny round photo beside account name at bottom left and action or time at bottom right. Typeset the following Chinese accurately. No extra content.
Column 1 teal dot “运行中” 2. First white card, pale lavender tag “夜间任务”, title “VerseNotch”, subtitle “播放器性能测试”, middle metric “5 小时剩余” 82% with a matching thin black bar 82 percent full, bottom “工作 A” and clock icon “02:18:36”. Second white card, lime tag “日常开发”, title “MolMind”, subtitle “分子视图优化”, “5 小时剩余” 54% with 54 percent black bar, “工作 B” and clock icon “00:46:12”.
Column 2 amber dot “等待额度” 2. Two white cards. Card 1 soft blue tag “我的 Codex”, title “IdeaLoom”, subtitle “编辑器重构”, a fine clock icon with “03:00 重置” and subtle pale grey pill “5 小时额度”. Card 2 lavender tag “夜间任务”, title “ScreenLocate”, subtitle “多屏定位测试”, clock icon “周一 09:00 重置”, pill “周额度”, portrait with name “开发专用”.
Column 3 violet dot “待处理” 2. Top white card with lime tag “日常开发”, title “GrayDraft”, subtitle “导出流程优化”, soft pink pill “等待审批”, bottom portrait “个人项目” and “回到窗口 ↗”. Lower card is the single visual accent in the board: beautiful pale mint green to aqua to periwinkle luminous mesh gradient across it, same shape as the other cards, straight and resting, no tilt, no cursor. Pale tag “夜间任务”, title “LongRun”, subtitle “客户端回归测试”, pill “等待确认”, bottom portrait “工作 A” and “回到窗口 ↗”.
Make all text sharp, substantial, spelled correctly and laid out like a real polished native application.
```

## [资源池与账号拖放](02-pool-drag.png)

第一张输入图为本组的守护任务图，第二张为原始看板参考图。

```text
Use case: ui-mockup. Image 1 is the master LongRun macOS window. Image 2 is a style reference ONLY for the lifted gradient card and dashed drop target. Make the matching SECOND screen of Image 1 with the user managing task pools, in the middle of dragging a dedicated account. 3:2 horizontal, exact same clean 1536x1024 edge-to-edge macOS app screenshot. Preserve ALL chrome, Mac traffic lights, infinity mark, entire pale sidebar including the existing words and bottom peach-pink “下次重置 03:00 / 查看额度 →” tile, icons, all alignments, typefaces, spacing, regular weight text, very pale neutral gray and white materials, button sizes and subtle radii of Image 1. Change the selected black circle in the rail from shield to the stacked layers icon. No external device, no bezel, no writing outside the app.

Update ONLY these contents in the workspace:
Top heading “资源池” then selected white capsule “任务池” and unselected “API 池”, upper right white capsule “＋ 新建资源池”. Second row the same wide pill search “搜索账号”, “筛选”, and a black primary pill “＋ 添加账号”.
Three even board columns, unchanged dimensions from image 1, with small dot left, label, tiny count on the right. The pools are “未分配” count 2 with a grey dot, “日常开发” count 2 with a mint dot, and “夜间任务” count 1 with a violet dot. Exactly two card positions per column, the same layout as in image 1.
Cards here are individual accounts. Each white rounded card begins with a small realistic round profile portrait, black medium account name, a small pastel status pill and a six-dot grip on the far right. Below, only two horizontal quota rows, each with a left text label, a right-aligned percentage and a thin black progress bar on a light grey track beneath, filled accurately. Bottom left is a small line clock icon and a grey reset time. Consistent alignment. One account per card, crisp accurate Chinese, no extra text.
Column 1: top white card “设计实验” pill “空闲”, “5 小时剩余” 75%, “本周剩余” 50%, “14:30 重置”. Bottom position is the vacant source of the dragged card. Leave a faint inset dashed rounded outline in this space and only a small subtle centered outline icon illustrating a hand dragging a card.
Column 2: top white card “工作 B” (woman from sidebar) pill “运行中”, “5 小时剩余” 54%, “本周剩余” 38%, “11:00 重置”. Bottom white card “个人项目” (man with glasses from sidebar) pill “待审批”, “5 小时剩余” 80%, “本周剩余” 60%, “16:00 重置”.
Column 3: top white card “工作 A” (man from sidebar) pill “运行中”, “5 小时剩余” 82%, “本周剩余” 64%, “14:30 重置”. Lower slot is a clearly indicated black rounded dashed drop target. One floating, lifted card over this slot, with a soft shadow, rotated slightly clockwise about 5 degrees, shifted slightly down and left to expose the dashed outline behind it as in Image 2. The floating card uses the beautiful luminous pastel aqua, spring mint and periwinkle mesh gradient of image 1. It has portrait, name “开发专用”, pastel white pill “空闲”, “5 小时剩余” 70%, “本周剩余” 25%, “17:00 重置”. A single small white macOS glove cursor with black outline on its grip, and a tiny black tooltip just above this card reading “松手加入夜间任务”. Keep this floating gradient card fully on screen. No other floating element. This is the hero interaction.
The result should look like the same native app as Image 1 in every respect. Prioritize visual fidelity and legible correct Chinese UI.
```

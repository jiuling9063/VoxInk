# API 连接

本页介绍「识别与润色」设置。旧版用户升级后会保留已有服务与密钥。

语音识别和文字润色可以独立选择本地模型或 API 连接。默认仍为本地识别、关闭润色；升级不会自动上传音频或文字。

## 添加与使用

1. 打开侧栏「识别与润色」。设置按「语音识别」和「文字润色」分成两张卡片。要使用润色，打开「文字润色」标题旁的开关。
2. 点「服务商」下方的当前名称。选择「本地模型」在本机运行，选择「已配置」下的账号立即切换，或在「添加服务商」下选择平台。菜单底部提供自定义接口。
3. 首次配置普通服务商时粘贴 API Key；如另一项功能已使用同一家服务商，可勾选「复用已保存的密钥」。默认接口、名称和适用模型已填好。没有默认模型或选择自定义接口时，会直接显示必要的模型和地址输入项。
4. 点击「保存并使用」即可选用该服务。关闭润色开关会保留当前选择，下次开启时继续使用。保存本身不发送模型请求，配置失败不会改变原选择。
5. 需要验证时，点击连接编辑窗口或当前服务旁的「测试连接」或「选音频测试」。测试会发送固定示例文字或所选音频，可能产生费用，不会向其他应用写入。

点击卡片右上角的齿轮可修改当前服务。已知的预设模型显示简称，悬停可查看完整 ID。点击当前模型名可以选择模型或手动输入 ID；「高级设置」提供名称、地址、超时、JSON 参数及删除入口；删除正在使用的连接前会提示切回本地模型。已保存的其他服务仍可从服务商选择器选择。

选择 API 转写后不要求下载本地识别模型。切换回「本地模型」时会重新准备本地模型。修改、删除或切换连接只能在当前任务结束后进行；删除正在选择的连接前，先切换服务。

## 用同一个方舟账号转写和润色

1. 在「语音识别」里选择「火山方舟」。预设为 [豆包 Seed 2.2 Turbo](https://docs.volcengine.com/docs/ark/coze-seed-2-2-turbo?lang=zh)，模型 ID 是 `doubao-seed-2-2-turbo-261215`。也可填写支持音频输入和文字输出的推理接入点 ID。
2. 同一份语落配置里已有方舟润色连接时，可以勾选「复用已保存的密钥」。新连接保存一份独立的钥匙串记录。以后更换密钥时，两条连接都需要更新。切换地址后不能把旧密钥带到其他主机。
3. 用一段不含隐私的短音频点「选音频测试」，核对结果后点「保存并使用」。原润色模型和方式保持不变。方舟需要为对应项目开通音频模型，当前使用[方舟音频理解](https://docs.volcengine.com/docs/ark/audio-understanding?lang=zh)，不使用豆包语音控制台的流式识别密钥。

## 接入其他平台

选「自定义接口」，填写基础地址或完整接口地址，按下表选择 API，再选择或输入模型 ID。服务商没有模型列表时仍可手动填写。自定义连接的识别与润色需分别配置。旧版转写连接继续按文件上传，新增预设不会自动改变它的请求格式。

| 语音识别菜单 | 适用平台示例 | 接口及音频字段 |
| --- | --- | --- |
| Audio Transcriptions | 硅基流动、OpenAI、Groq | `audio/transcriptions`，multipart 文件 |
| Responses API · audio_url | [火山方舟](https://docs.volcengine.com/docs/ark/audio-understanding?lang=zh)、[OpenRouter](https://openrouter.ai/docs/guides/overview/multimodal/audio) | `responses`，在 `input_audio.audio_url` 传 WAV Data URI，`store: false` |
| Chat Completions · input_audio | [Google Gemini](https://ai.google.dev/gemini-api/docs/openai#audio-understanding) 等兼容接口 | `chat/completions`，`input_audio.data` 传原始 Base64，`format` 为 `wav` |
| Qwen-ASR · Data URI | [百炼千问 ASR](https://help.aliyun.com/zh/model-studio/qwen-asr-api-reference) | `chat/completions`，`input_audio.data` 传 WAV Data URI，不附加转写指令 |

音频随单次请求发送，不需要自己搭建文件服务。多模态模型收到的是逐字转写要求，润色仍由独立的润色设置控制。没有有效语音、结果为空或出现截断时不会自动写入。模型有可能误听、回答录音中的问题或改写原文，请先用工作台核对。API 计费与服务端数据保留规则取决于服务商。

## 服务商预设

预设按用途筛选，保留自定义接口。新增音频格式于 2026-12-18 按官方文档和本机模拟服务核对，尚未实测所有线上账号与模型。需要使用各服务商自己的密钥和已开通的模型，地区或专属套餐地址可自行修改。

| 服务商 / 官方文档 | 基础接口地址 | 可选用途 |
| --- | --- | --- |
| [硅基流动](https://docs.siliconflow.cn/docs/api/chat-completions-post) | `https://api.siliconflow.cn/v1` | 润色、文件转写 |
| [OpenAI](https://developers.openai.com/api/docs) | `https://api.openai.com/v1` | 润色、文件转写 |
| [DeepSeek](https://api-docs.deepseek.com) | `https://api.deepseek.com` | 润色 |
| [阿里云百炼](https://help.aliyun.com/zh/model-studio/compatibility-of-openai-with-dashscope) | `https://dashscope.aliyuncs.com/compatible-mode/v1` | 润色、Qwen-ASR |
| [火山方舟](https://docs.volcengine.com/docs/ark/quick-start?lang=zh) | `https://ark.cn-beijing.volces.com/api/v3` | 润色、Responses 音频 |
| [智谱](https://docs.bigmodel.cn/cn/guide/develop/openai/introduction) | `https://open.bigmodel.cn/api/paas/v4` | 润色 |
| [Kimi](https://platform.kimi.com/docs/get-api-key) | `https://api.moonshot.cn/v1` | 润色 |
| [Google Gemini](https://ai.google.dev/gemini-api/docs/openai) | `https://generativelanguage.googleapis.com/v1beta/openai` | 润色、Chat 音频 |
| [Groq](https://console.groq.com/docs/speech-to-text) | `https://api.groq.com/openai/v1` | 润色、文件转写 |
| [OpenRouter](https://openrouter.ai/docs/quickstart) | `https://openrouter.ai/api/v1` | 润色、Responses 音频 |

选择尚未配置的服务商会打开设置表单，取消不会改变当前服务；保存后才选用。选择已配置服务会直接切换，但不会自动发请求。已有连接保留原地址、模型、参数和钥匙串记录。密钥复用仅允许同一家内置服务商的准确接口，修改为其他地址后需单独填写密钥。

点击模型名可搜索或手动输入 ID，再明确选择。API Key 支持系统粘贴和「粘贴」按钮，保持掩码显示；编辑时留空保留已有密钥。超时、额外 JSON 参数和清除密钥放在「高级设置」。

旧方舟连接可在「识别与润色 → 文字润色 → 齿轮」中将 API 改为 Responses API，点「测试连接」验证后选择「保存并使用」。也可以切回 Chat Completions。

## 获取模型

在设置页或连接编辑窗口点击当前模型名，即可查看该平台的模型目录。点击后，按当前连接地址和密钥请求模型列表；无需认证的本机服务可以不填密钥。获取列表不发送音频或待润色文字。

- 通用接口请求同一地址前缀下的 `models`。硅基流动使用 `sub_type=speech-to-text/chat`，百炼使用原生模型目录的 `ASR/TG` 分类，OpenRouter 按用途筛选音频或文本输入，并要求文本输出；支持分页的目录会继续获取后续页。
- 优先按官方能力、输入/输出类型区分转写和润色，过滤明确不相关的语音合成、向量、重排、图像和视频生成模型。未提供类型时，仅对明确的专用模型名称作辅助排除；无法确认用途的 ID 保留在“用途未标注”中，可搜索、展开和选择，不以预设模型白名单限制自定义部署。
- 获取列表本身不更换模型。设置页明确选择后保存；编辑窗口明确选择后更新草稿，点击“保存并使用”才保存。
- 失败、取消或关闭列表保留当前配置，可随时手动输入 ID。切换模型时，仅清除与旧模型绑定的默认参数；用户自行设置的参数保留。
- 获取使用当前连接已保存、刚输入或明确复用的密钥。改为其他服务地址时，不携带旧地址的已保存密钥。
- 服务端不提供兼容目录、认证不足或返回格式不兼容时，会显示错误并保留手动输入；内置平台提供官方文档入口。火山方舟普通 `/models` 已使用现有 API Key 实测获取成功；其另行提供的管理 API 使用独立 Access Key，本应用不会把推理密钥转发至管理接口。通用获取入口不代表每家服务端都提供兼容目录，也不代表返回模型的额度、调用权限、质量及推理协议均已实测兼容。

接口依据：[硅基流动 List Models](https://api-docs.siliconflow.cn/docs/api/models-get)、[百炼模型列表](https://help.aliyun.com/zh/model-studio/list-models)、[OpenRouter Models](https://openrouter.ai/docs/api/api-reference/models/get-models)、[火山方舟 ListFoundationModels](https://docs.volcengine.com/docs/ark/list-foundation-models-api?lang=zh)。

## 硅基流动与润色方式

新建硅基流动连接默认使用 `Qwen/Qwen3-ASR-1.7B` 识别、`Qwen/Qwen3.5-122B-A10B` 润色；润色关闭思考并使用 temperature=0.2。两项可复用同一个硅基流动账号的密钥，无需另申请千问官方账号。已有连接不会被默认值覆盖，可点击当前模型名手动输入或从列表选择。

「原样整理」保留原句，只整理标点、停顿和少量重复；「自然润色」允许局部语序调整和口语整理，仍保留事实、数字、否定和不确定性。本地与云端共用这两个选项。未设置过模式的用户默认原样整理，已设置的模式升级后保持不变。保护规则是启发式检查，重要内容仍需核对。

## 当前支持的协议

| 用途 | 协议和要求 |
| --- | --- |
| Responses 润色 | 火山方舟默认使用，自定义接口可手选。向 `responses` 发送模型 ID 和输入消息，从助手消息的 `output_text` 读取正文。单次请求默认设置 `store: false`。 |
| 润色 | OpenAI Chat Completions：向 `chat/completions` 发送 JSON `model`、`messages`、`stream: false`；读取 `choices[0].message.content`，接受 `stop` 和 `length`，后者会提示结果可能被截断 |
| 文件转写 | OpenAI Audio Transcriptions：向 `audio/transcriptions` 发送 multipart 的 `file`、`model`、`response_format: json`；读取 JSON `text` |
| 认证 | 可选 `Authorization: Bearer <API Key>`；无需认证的本机服务可不填 |

兼容文本协议不代表兼容音频协议。上表以外的专用签名、专有 JSON 或实时 WebSocket 接口仍需要适配。音频沿用现有上限：单次最长 60 秒，上传前统一为单声道 16 kHz WAV，并检测有效语音。自动检测时不指定语种。粤语在文件转写中使用 `zh`，百炼 Qwen-ASR 使用 `asr_options.language=yue`，多模态接口使用语言提示。

公网服务须使用 HTTPS。本机回环地址、`.local` 主机和 10/8、172.16/12、192.168/16、169.254/16 网段可使用 HTTP，仅在可信局域网内选用。接口重定向不会被自动跟随，请填写最终地址。

润色连接可以填写额外 JSON 请求参数，以适应不同服务商。是否关闭思考、输出上限及参数名称应查服务商文档；不要填写密钥。不能覆盖模型、消息、流式、工具或认证字段。所有服务商均支持手动输入模型 ID，并可点击当前模型名获取目录；列表可用性取决于服务端接口和认证权限。

协议参考：[Chat Completions](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create)、[Audio Transcriptions](https://developers.openai.com/api/reference/resources/audio/subresources/transcriptions/methods/create)。

## 等待、失败与原文保护

- 每个连接可设置 1–120 秒总等待上限，默认 30 秒。请求不自动重试，也不自动切换服务商。
- 润色整理标点、中文独立停顿词和相邻重复句段。数字、代码、网址、路径、引用文字、否定与不确定表达受到保守检查；长度受限时提示可能截断，仍会校验内容。校验失败时保留未润色文字。这是启发式检查，不是语义正确性的保证。
- 本地润色继续使用现有本地模型与校验流程。词典、字形处理、原始转写查看和写入安全检查对 API 模式继续生效。
- 转写失败显示认证、限流、超时或协议错误，沿用未完成录音恢复流程。可检查连接后重试，如已安装本地模型，也可点“改用本地识别重试”，本次重试不会更改默认连接。
- Esc 取消网络请求与本次写入，晚到结果不能进入历史或自动粘贴。

## 数据与密钥

密钥仅保存在 macOS 钥匙串，不写入偏好文件、日志或仓库。编辑时留空保留已有密钥；更改服务地址时需要重新填写密钥或明确清除，避免把原密钥误发给新地址。

启用 API 转写会发送音频；启用 API 润色会发送经本机词典和字形处理后的文字。本机录音清理不代表服务商端删除；服务商的数据保留规则由其政策决定。服务商错误正文不直接显示，避免其回显输入或认证信息。

## 验证命令

在本项目当前 macOS 开发环境中：

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift test \
  --package-path app --scratch-path /tmp/voxink-app-xcode-beta
python3 script/check_localizations.py
```

自动测试不需要真实 API Key，不会访问付费模型。接入实际服务商后，仍需用自己的连接执行一次测试，核对该模型的协议兼容性、费用和端到端速度。

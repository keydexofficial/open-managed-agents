# 工作区选择器

选择器展示服务端返回的可访问工作区，保留现有切换行为和 Default 展示名称。

工作区由 LangRouter project 同步而来，OMA 选择器只保留列表与切换行为，不再显示“创建工作区”或“管理工作区”入口，也不再提供 `/settings/workspaces` 管理页。创建、归档和重命名在 LangRouter dashboard 完成；OMA 下次 bootstrap 或刷新目录时读取最新 project。

验收覆盖空间列表与切换；组件回归确认有管理权限时也不出现创建/管理入口。刷新列表时重新选择仍可访问的当前空间；当前空间已归档或失去访问权限时，沿用 Default 回退规则并同步导航、请求上下文与偏好。归档列表仅由 LangRouter dashboard 查询，不进入工作区选择器。

账号菜单与工作区成员表按服务端有效角色展示“用户 / 管理员”，中英文分别为 User / Admin 和用户 / 管理员。组织成员编辑与邀请也只提供这两个选项。未知或缺失角色的展示降级为用户，不能暗示管理员权限；实际可见入口仍由服务端权限控制。切换 MCP Tunnel 列表或详情时，进入目标工作区列表，丢弃旧 Tunnel ID 和查询参数。

## 平台管理员目标组织访问（2026-10-28）

平台目标组织及工作区仅存当前标签 sessionStorage。身份 bootstrap 后验证账号，再带目标头 bootstrap 和工作区目录安装 scope；不写普通偏好。退出先使旧 generation 失效、取消请求/SSE/下载、清缓存、Console scope 与标签目标，再返回刚访问的目标组织详情页 `/platform-admin/organizations/{targetOrganizationUuid}`；目标缺失时回退 `/platform-admin`。退出无需网络，不恢复原组织或工作区。普通组织切换清除平台目标后按所选真实组织安装 scope。管理门控使用当前组织有效权限，成员列表不增加虚拟组织。

完整权限及进入/退出合同见 [平台超级管理员设计](../platform-super-admin.md)。

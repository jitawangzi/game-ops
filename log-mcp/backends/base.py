"""通用只读 Log MCP Server 后端接口定义。"""

from __future__ import annotations

from abc import ABC, abstractmethod
from typing import Any


class LogBackend(ABC):
    """日志存储后端抽象基类。切换存储时仅需新增实现类并在工厂中注册。"""

    @abstractmethod
    def health(
        self,
        env: str | None = None,
        start_time: str | None = None,
        end_time: str | None = None,
    ) -> dict[str, Any]:
        """检查后端连通性并返回指定时间窗内的基础服务统计。"""

    @abstractmethod
    def get_player_timeline(
        self,
        player_id: str | None = None,
        start_time: str = "",
        end_time: str = "",
        env: str | None = None,
        include_bi: bool = False,
        levels: list[str] | None = None,
        limit: int = 100,
        account_id: str | None = None,
        order: str = "latest",
    ) -> dict[str, Any]:
        """按时间顺序查询单个玩家或账号跨进程日志（可选混排 BI 流水）。"""

    @abstractmethod
    def get_trace_detail(
        self,
        trace_id: str,
        start_time: str | None = None,
        end_time: str | None = None,
        env: str | None = None,
        limit: int = 200,
    ) -> dict[str, Any]:
        """按 trace_id 拉取跨服务完整调用链路日志。"""

    @abstractmethod
    def search_by_code_anchor(
        self,
        logger_or_class: str | None,
        keyword: str | None,
        start_time: str,
        end_time: str,
        env: str | None = None,
        level: str | None = None,
        server_id: str | None = None,
        node_id: str | None = None,
        search_stack: bool = True,
        limit: int = 100,
        match_mode: str = "auto",
    ) -> dict[str, Any]:
        """根据源码 Logger/类名或关键日志文案反查全服命中日志。"""

    @abstractmethod
    def aggregate_errors(
        self,
        start_time: str,
        end_time: str,
        env: str | None = None,
        node_id: str | None = None,
        server_id: str | None = None,
        limit: int = 30,
    ) -> dict[str, Any]:
        """按错误类与 Logger 聚合错误数与受影响样本。"""

    @abstractmethod
    def locate_player_nodes(
        self,
        player_id: str | None = None,
        start_time: str = "",
        end_time: str = "",
        env: str | None = None,
        account_id: str | None = None,
    ) -> dict[str, Any]:
        """定位玩家或账号在时间窗口内活跃过的物理节点与时间范围。"""

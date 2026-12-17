-- ================================================================================================
-- Weblogs.dbo.dm_clientIP
--
-- A dimension table holding the raw Client IP value, and any relevant WHOIS data
--
-- isBlocked = 1 means traffic from this address is not counted as human in the marts. It is set
-- by pr_maintainIPBlockList (malicious activity, impersonated bots) and pr_clientIP_classify
-- (datacenter networks), and cleared by pr_clientIP_classify when a residential, mobile or
-- privacy-relay address has been clean for 'Bot Detection - Unblock Residential After Days'.
--
--   ipBinary        the address as 16 bytes (IPv4 mapped into IPv6); see fn_ipToBinary
--   networkType     private, allow, bot (on a verified bot list), privacy-relay, datacenter,
--                   residential, mobile, business or unknown; set by pr_clientIP_classify
--   networkName     the matching list (dm_ipListSource) or network name (dm_asnRange)
--   ipListFamily    for verified bots, the operator whose published list holds this address
--   asn             the autonomous system announcing the address
--   blockReason     why isBlocked is 1: malicious-agent, attack-request, sql-login,
--                   impersonator or datacenter (several reasons: the latest)
--   blockedDate, lastBadDate, unblockedDate   when blocked, last seen misbehaving, last unblocked
-- ================================================================================================
/****** Object:  Table [dbo].[dm_clientIP]    Script Date: 11/6/2026 9:48:28 AM ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[dm_clientIP](
	[ukey] [int] IDENTITY(1,1) NOT NULL,
	[clientIP] [varchar](50) NULL,
	[dateAdded] [datetime] NULL,
	[isBlocked] [bit] NULL,
	[ipBinary] [binary](16) NULL,
	[networkType] [varchar](20) NULL,
	[networkName] [varchar](400) NULL,
	[ipListFamily] [varchar](50) NULL,
	[asn] [int] NULL,
	[classifiedDate] [datetime] NULL,
	[blockReason] [varchar](30) NULL,
	[blockedDate] [datetime] NULL,
	[lastBadDate] [datetime] NULL,
	[unblockedDate] [datetime] NULL
) ON [PRIMARY]
GO
/****** Object:  Index [ix_dm_clientIP_ukey]    Script Date: 11/6/2026 9:48:28 AM ******/
CREATE CLUSTERED INDEX [ix_dm_clientIP_ukey] ON [dbo].[dm_clientIP]
(
	[ukey] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON, FILLFACTOR = 80, OPTIMIZE_FOR_SEQUENTIAL_KEY = OFF) ON [PRIMARY]
GO
SET ANSI_PADDING ON
GO
/****** Object:  Index [ix_dm_clientIP_clientIP]    Script Date: 11/6/2026 9:48:28 AM ******/
CREATE UNIQUE NONCLUSTERED INDEX [ix_dm_clientIP_clientIP] ON [dbo].[dm_clientIP]
(
	[clientIP] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON, FILLFACTOR = 90, OPTIMIZE_FOR_SEQUENTIAL_KEY = OFF) ON [PRIMARY]
GO
ALTER TABLE [dbo].[dm_clientIP] ADD  DEFAULT (getdate()) FOR [dateAdded]
GO
ALTER TABLE [dbo].[dm_clientIP] ADD  DEFAULT ((0)) FOR [isBlocked]
GO
CREATE NONCLUSTERED INDEX [ix_dm_clientIP_classifiedDate] ON [dbo].[dm_clientIP]
(
	[classifiedDate] ASC
)
INCLUDE([isBlocked], [networkType]) WITH (FILLFACTOR = 80) ON [PRIMARY]
GO
-- internal and network-type lookups (pr_mart_site)
CREATE NONCLUSTERED INDEX [ix_clientIP_networkType_ukey] ON [dbo].[dm_clientIP]
(
	[networkType] ASC,
	[ukey] ASC
) WITH (FILLFACTOR = 80) ON [PRIMARY]
GO

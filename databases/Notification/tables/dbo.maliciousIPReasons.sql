/****** Object:  Table [dbo].[maliciousIPReasons]    Script Date: 12/20/2026 ******/
-- The evidence behind maliciousIPs: one row per episode of each kind (reason), extended while it continues.
-- minYMD and maxYMD are UTC.
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[maliciousIPReasons](
	[ymd] [datetime] NULL DEFAULT (getdate()),
	[ukey] [bigint] IDENTITY(1,1) NOT NULL,
	[ukey_maliciousIP] [bigint] NULL,
	[minYMD] [datetime] NULL,
	[maxYMD] [datetime] NULL,
	[example1] [varchar](8000) NULL,
	[example2] [varchar](8000) NULL,
	[reason] [varchar](30) NULL
) ON [PRIMARY]
GO
CREATE CLUSTERED INDEX [ix_maliciousIPReasons_ukey] ON [dbo].[maliciousIPReasons] ([ukey]) WITH (FILLFACTOR = 60)
GO
CREATE NONCLUSTERED INDEX [ix_maliciousIPReasons_maliciousIP_ukey] ON [dbo].[maliciousIPReasons] ([ukey_maliciousIP], [ukey]) WITH (FILLFACTOR = 60)
GO

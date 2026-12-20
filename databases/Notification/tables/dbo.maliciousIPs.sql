/****** Object:  Table [dbo].[maliciousIPs]    Script Date: 12/20/2026 ******/
-- Every address pr_maintainIPBlockList has caught misbehaving. isMalicious = 1: blocked at the firewall now.
-- detectedCount: how many times it has been caught (repeat offenders stay blocked). Evidence times are UTC,
-- run times (ymd, notMaliciousYMD, reactivatedYMD) local.
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[maliciousIPs](
	[ymd] [datetime] NULL DEFAULT (getdate()),
	[ukey] [bigint] IDENTITY(1,1) NOT NULL,
	[ukey_clientIP] [bigint] NULL,
	[ipAddress] [varchar](100) NULL,
	[isMalicious] [bit] NULL DEFAULT ((0)),
	[detectedCount] [int] NULL DEFAULT ((0)),
	[lastMaliciousYMD] [datetime] NULL,
	[notMaliciousYMD] [datetime] NULL,
	[reactivatedYMD] [datetime] NULL
) ON [PRIMARY]
GO
CREATE CLUSTERED INDEX [ix_maliciousIPs_ukey] ON [dbo].[maliciousIPs] ([ukey]) WITH (FILLFACTOR = 60)
GO
CREATE NONCLUSTERED INDEX [ix_maliciousIPs_ipAddress_ukey] ON [dbo].[maliciousIPs] ([ipAddress], [ukey]) WITH (FILLFACTOR = 60)
GO

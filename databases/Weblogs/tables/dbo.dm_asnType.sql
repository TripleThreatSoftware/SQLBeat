-- ================================================================================================
-- Weblogs.dbo.dm_asnType
--
-- The kind of network behind an autonomous system number, where it is known: residential,
-- mobile, business, datacenter or privacy-relay. Seeded by pr_botDetection_seed with the
-- largest US and international providers (isSeed = 1); add your own rows (isSeed = 0) to
-- correct or extend it. An exact entry here beats the keyword rules in dm_asnKeyword.
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
IF OBJECT_ID(N'dbo.dm_asnType', N'U') IS NULL
BEGIN
	CREATE TABLE [dbo].[dm_asnType](
		[asn] [int] NOT NULL CONSTRAINT [pk_dm_asnType] PRIMARY KEY CLUSTERED,
		[networkType] [varchar](20) NOT NULL,
		[asnName] [varchar](200) NULL,
		[isSeed] [bit] NOT NULL CONSTRAINT [df_dm_asnType_isSeed] DEFAULT (0),
		[dateAdded] [datetime] NOT NULL CONSTRAINT [df_dm_asnType_dateAdded] DEFAULT (getdate())
	)
END
GO

-- ================================================================================================
-- Weblogs.dbo.dm_asnKeyword
--
-- Fallback rules for networks not in dm_asnType: a word in the network's registered name
-- (dm_asnRange.asnDescription) that suggests its kind, such as HOSTING (datacenter) or
-- WIRELESS (mobile). The highest priority match wins. Networks matching nothing are 'unknown',
-- and are treated like business networks: their not-human flag does not expire.
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
IF OBJECT_ID(N'dbo.dm_asnKeyword', N'U') IS NULL
BEGIN
	CREATE TABLE [dbo].[dm_asnKeyword](
		[ukey] [int] IDENTITY(1,1) NOT NULL CONSTRAINT [pk_dm_asnKeyword] PRIMARY KEY CLUSTERED,
		[keyword] [varchar](100) NOT NULL,
		[networkType] [varchar](20) NOT NULL,
		[priority] [int] NOT NULL CONSTRAINT [df_dm_asnKeyword_priority] DEFAULT (50),
		[isSeed] [bit] NOT NULL CONSTRAINT [df_dm_asnKeyword_isSeed] DEFAULT (0)
	)
	CREATE UNIQUE NONCLUSTERED INDEX [ix_dm_asnKeyword_keyword] ON [dbo].[dm_asnKeyword] ([keyword])
END
GO

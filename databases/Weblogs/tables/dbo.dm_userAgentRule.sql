-- ================================================================================================
-- Weblogs.dbo.dm_userAgentRule
--
-- The patterns that decide whether a user agent is a person or a bot, used by
-- fn_classifyUserAgent (for new user agents, at import) and pr_userAgents_reclassify (daily,
-- for all of them). pattern is a LIKE pattern; IIS logs write spaces as '+'.
--
--   ruleAction  bot        not human
--               malicious  not human, and marks the user agent malicious (its addresses feed
--                          pr_maintainIPBlockList), unless it claims a verifiable bot or an
--                          allow rule also matches
--               allow      not human, never malicious (your own crawlers, for example)
--               human      a person, whatever else matches (fixes false positives)
--   claimsFamily  the operator a verifiable bot claims to be (Google, Bing...). Its addresses
--                 are checked against that operator's published list; anything else using
--                 the name is an impersonator.
--   priority    the most specific matching rule (highest priority) names the bot
--   isSeed      1 = maintained by pr_botDetection_seed; add your own rules with isSeed = 0
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
IF OBJECT_ID(N'dbo.dm_userAgentRule', N'U') IS NULL
BEGIN
	CREATE TABLE [dbo].[dm_userAgentRule](
		[ukey] [int] IDENTITY(1,1) NOT NULL CONSTRAINT [pk_dm_userAgentRule] PRIMARY KEY CLUSTERED,
		[pattern] [varchar](400) NOT NULL,
		[ruleAction] [varchar](20) NOT NULL,
		[category] [varchar](30) NULL,
		[botName] [varchar](100) NULL,
		[claimsFamily] [varchar](50) NULL,
		[priority] [int] NOT NULL CONSTRAINT [df_dm_userAgentRule_priority] DEFAULT (50),
		[isEnabled] [bit] NOT NULL CONSTRAINT [df_dm_userAgentRule_isEnabled] DEFAULT (1),
		[isSeed] [bit] NOT NULL CONSTRAINT [df_dm_userAgentRule_isSeed] DEFAULT (0),
		[notes] [varchar](500) NULL,
		[dateAdded] [datetime] NOT NULL CONSTRAINT [df_dm_userAgentRule_dateAdded] DEFAULT (getdate()),
		[dateModified] [datetime] NOT NULL CONSTRAINT [df_dm_userAgentRule_dateModified] DEFAULT (getdate())
	)
	CREATE UNIQUE NONCLUSTERED INDEX [ix_dm_userAgentRule_pattern_action] ON [dbo].[dm_userAgentRule] ([pattern], [ruleAction])
END
GO

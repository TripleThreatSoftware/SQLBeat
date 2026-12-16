-- ================================================================================================
-- Weblogs.dbo.fn_isMaliciousUserAgent
--
-- 1 if a user agent should mark its addresses as malicious for pr_maintainIPBlockList; see
-- fn_classifyUserAgent. Bots that claim a verifiable operator (Googlebot and the like) are not
-- malicious by name: pr_maintainIPBlockList checks their addresses instead.
--
-- select dbo.fn_isMaliciousUserAgent('sqlmap/1.8')
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE function [dbo].[fn_isMaliciousUserAgent](@cUserAgent varchar(2000))
returns bit
as
begin
	return (select top 1 isMalicious from dbo.fn_classifyUserAgent(@cUserAgent))
end
GO

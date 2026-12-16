-- ================================================================================================
-- Weblogs.dbo.dm_asnRange
--
-- Which network (autonomous system) announces each block of addresses, from the free IPtoASN
-- database (https://iptoasn.com, public domain), refreshed weekly by pr_ipLists_refresh.
-- Ranges do not overlap. asn 0 means the range is not routed. Used by pr_clientIP_classify to
-- tell residential and mobile networks from business and hosting networks, with dm_asnType
-- and dm_asnKeyword.
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
IF OBJECT_ID(N'dbo.dm_asnRange', N'U') IS NULL
BEGIN
	CREATE TABLE [dbo].[dm_asnRange](
		[rangeStart] [binary](16) NOT NULL,
		[rangeEnd] [binary](16) NOT NULL,
		[asn] [int] NOT NULL,
		[countryCode] [varchar](10) NULL,
		[asnDescription] [varchar](400) NULL,
		CONSTRAINT [pk_dm_asnRange] PRIMARY KEY CLUSTERED ([rangeStart])
	)
END
GO

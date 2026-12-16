-- ================================================================================================
-- Weblogs.dbo.fn_cidrToRange
--
-- The first and last address of a CIDR block (1.2.3.0/24, 2001:db8::/32), as 16-byte values in
-- the form fn_ipToBinary returns. A bare address is a block of one. No rows for invalid input.
-- Used for hand-maintained lists (pr_ipList_addManual); downloaded lists are converted by
-- Get-IPList.ps1, which does the same arithmetic.
--
-- select * from dbo.fn_cidrToRange('66.249.64.0/19')
-- ================================================================================================
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE function [dbo].[fn_cidrToRange] (@cCidr varchar(100))
returns @tRange table (rangeStart binary(16), rangeEnd binary(16), ipVersion tinyint, cidr varchar(60))
as
begin
	declare @cAddress varchar(100), @nPrefix int, @nPos int, @nVersion tinyint
	declare @bAddress binary(16), @vStart varbinary(16) = 0x, @vEnd varbinary(16) = 0x
	declare @i int = 1, @nBits int, @nMask int, @nByte int

	set @cCidr = ltrim(rtrim(isnull(@cCidr, '')))
	set @nPos = charindex('/', @cCidr)
	if @nPos > 0
	begin
		set @cAddress = left(@cCidr, @nPos - 1)
		if substring(@cCidr, @nPos + 1, 10) like '%[^0-9]%' or len(substring(@cCidr, @nPos + 1, 10)) not between 1 and 3
			return
		set @nPrefix = convert(int, substring(@cCidr, @nPos + 1, 10))
	end
	else
		set @cAddress = @cCidr

	set @bAddress = dbo.fn_ipToBinary(@cAddress)
	if @bAddress is null
		return

	set @nVersion = case when charindex(':', @cAddress) > 0 then 6 else 4 end
	if @nVersion = 4
	begin
		set @nPrefix = isnull(@nPrefix, 32)
		if @nPrefix not between 0 and 32
			return
		set @nPrefix = @nPrefix + 96	-- the IPv4 bits sit in the last 32 of 128
	end
	else
	begin
		set @nPrefix = isnull(@nPrefix, 128)
		if @nPrefix not between 0 and 128
			return
	end

	-- byte by byte: keep the network bits for the start, set the host bits for the end
	while @i <= 16
	begin
		set @nBits = @nPrefix - (@i - 1) * 8
		set @nBits = case when @nBits < 0 then 0 when @nBits > 8 then 8 else @nBits end
		set @nMask = 256 - power(2, 8 - @nBits)
		set @nByte = convert(int, substring(@bAddress, @i, 1))
		set @vStart = @vStart + convert(binary(1), convert(tinyint, @nByte & @nMask))
		set @vEnd = @vEnd + convert(binary(1), convert(tinyint, @nByte | (255 - @nMask)))
		set @i = @i + 1
	end

	insert into @tRange (rangeStart, rangeEnd, ipVersion, cidr)
	values (convert(binary(16), @vStart), convert(binary(16), @vEnd), @nVersion,
		@cAddress + '/' + convert(varchar(3), case when @nVersion = 4 then @nPrefix - 96 else @nPrefix end))
	return
end
GO

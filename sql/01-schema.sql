/* ============================================================================
   InventoryRag · SQL Server 2025 (17.x) 初始化脚本
   语料：项目 README 清单（Markdown）
   要求：SQL Server 2025 Developer/Enterprise（VECTOR 类型 + VECTOR_DISTANCE）
   用法：sqlcmd -S localhost,1433 -U sa -P '<pwd>' -C -i sql/01-schema.sql
   说明：脚本可重复执行（幂等），不会删数据
   ============================================================================ */

IF DB_ID(N'InventoryRag') IS NULL
    CREATE DATABASE InventoryRag;
GO
ALTER DATABASE InventoryRag SET COMPATIBILITY_LEVEL = 170;   -- 新特性需要 170
GO
USE InventoryRag;
GO

/* ---------------------------------------------------------------- 版本表 */
IF OBJECT_ID(N'dbo.SchemaVersion', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.SchemaVersion
    (
        Version   INT          NOT NULL PRIMARY KEY,
        AppliedAt DATETIME2(3) NOT NULL CONSTRAINT DF_SchemaVersion_At DEFAULT SYSUTCDATETIME(),
        Note      NVARCHAR(200) NULL
    );
    INSERT dbo.SchemaVersion (Version, Note) VALUES (1, N'readme inventory: chunks + projects + fulltext');
END
GO

/* ---------------------------------------------------------------- 文档表 */
IF OBJECT_ID(N'dbo.Documents', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Documents
    (
        DocumentId    UNIQUEIDENTIFIER NOT NULL
                      CONSTRAINT PK_Documents PRIMARY KEY
                      CONSTRAINT DF_Documents_Id DEFAULT NEWSEQUENTIALID(),
        SourcePath    NVARCHAR(500)    NOT NULL,   -- data/projects/order-service/README.md
        ProjectKey    VARCHAR(64)      NULL,       -- 由路径或 front matter 推导
        Title         NVARCHAR(300)    NOT NULL,
        DocType       VARCHAR(32)      NOT NULL CONSTRAINT DF_Documents_Type DEFAULT ('readme'),
        EffectiveDate DATE             NULL,       -- front matter 的 updated 字段
        ContentSha256 CHAR(64)         NOT NULL,   -- 规范化 markdown 的 SHA-256
        ChunkCount    INT              NOT NULL CONSTRAINT DF_Documents_Chunks DEFAULT (0),
        IngestedAt    DATETIME2(3)     NOT NULL CONSTRAINT DF_Documents_At DEFAULT SYSUTCDATETIME(),
        CONSTRAINT UQ_Documents_Hash UNIQUE (ContentSha256)
    );
    CREATE INDEX IX_Documents_Project ON dbo.Documents (ProjectKey, DocType);
END
GO

/* ---------------------------------------------------------------- 分块表 */
/* 换 embedding 模型时：VECTOR(1024) 与 appsettings Embedding:Dimensions 必须同时改，
   并更新 EmbeddingModel；不同模型的向量不能混查（维度相同也不行）。 */
IF OBJECT_ID(N'dbo.Chunks', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Chunks
    (
        ChunkId        BIGINT           IDENTITY(1,1) NOT NULL
                       CONSTRAINT PK_Chunks PRIMARY KEY,
        DocumentId     UNIQUEIDENTIFIER NOT NULL
                       CONSTRAINT FK_Chunks_Documents REFERENCES dbo.Documents (DocumentId)
                       ON DELETE CASCADE,
        ProjectKey     VARCHAR(64)      NULL,      -- 冗余自 Documents，便于过滤
        Ordinal        INT              NOT NULL,  -- 文档内顺序，用于邻居扩展
        SectionPath    NVARCHAR(400)    NULL,      -- "项目清单 > 服务列表"
        HeadingLevel   TINYINT          NOT NULL CONSTRAINT DF_Chunks_Level DEFAULT (0),
        ChunkKind      VARCHAR(16)      NOT NULL CONSTRAINT DF_Chunks_Kind DEFAULT ('section'),
        Text           NVARCHAR(MAX)    NOT NULL,
        SearchText     NVARCHAR(MAX)    NULL,      -- CJK bigram + 英文原词，供 FTS 用
        TokenCount     INT              NOT NULL,
        Embedding      VECTOR(1024)     NOT NULL,
        EmbeddingModel VARCHAR(64)      NOT NULL,  -- 例：bge-m3-int8
        Metadata       NVARCHAR(MAX)    NULL
                       CONSTRAINT CK_Chunks_Meta CHECK (Metadata IS NULL OR ISJSON(Metadata) = 1),
        CreatedAt      DATETIME2(3)     NOT NULL CONSTRAINT DF_Chunks_At DEFAULT SYSUTCDATETIME(),
        CONSTRAINT UQ_Chunks_Doc_Ord UNIQUE (DocumentId, Ordinal)
    );
    CREATE INDEX IX_Chunks_Document ON dbo.Chunks (DocumentId);
    CREATE INDEX IX_Chunks_Project  ON dbo.Chunks (ProjectKey, ChunkKind);
END
GO

/* ------------------------------------------------- 结构化通道：项目清单 */
/* 同一项目可能在多份 README 里出现；这里按 ProjectKey 唯一，导入时 MERGE（后者覆盖），
   MentionCount 记录出现过几次。报告里统计 overwritten 数，用来发现文档冲突。 */
IF OBJECT_ID(N'dbo.Projects', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Projects
    (
        ProjectKey      VARCHAR(64)    NOT NULL CONSTRAINT PK_Projects PRIMARY KEY,
        DisplayName     NVARCHAR(200)  NOT NULL,
        Owner           VARCHAR(64)    NULL,       -- 归一后不带 @
        Status          VARCHAR(16)    NULL,       -- active | archived | legacy
        Runtime         VARCHAR(32)    NULL,       -- dotnet | dotnetfx | node | python
        RuntimeVersion  VARCHAR(32)    NULL,       -- 8.0 | 4.8 | 20
        RepoUrl         NVARCHAR(400)  NULL,
        UpdatedAt       DATE           NULL,
        MentionCount    INT            NOT NULL CONSTRAINT DF_Projects_Mention DEFAULT (1),
        SourceDocumentId UNIQUEIDENTIFIER NOT NULL
                        CONSTRAINT FK_Projects_Documents REFERENCES dbo.Documents (DocumentId),
        SourceRow       INT            NOT NULL,
        LastSeenAt      DATETIME2(3)   NOT NULL CONSTRAINT DF_Projects_Seen DEFAULT SYSUTCDATETIME()
    );
    CREATE INDEX IX_Projects_Runtime ON dbo.Projects (Runtime, RuntimeVersion, Status);
    CREATE INDEX IX_Projects_Owner   ON dbo.Projects (Owner);
END
GO

IF OBJECT_ID(N'dbo.ProjectDependencies', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.ProjectDependencies
    (
        DependencyId    BIGINT       IDENTITY(1,1) CONSTRAINT PK_ProjectDependencies PRIMARY KEY,
        ProjectKey      VARCHAR(64)  NOT NULL
                        CONSTRAINT FK_Deps_Projects REFERENCES dbo.Projects (ProjectKey) ON DELETE CASCADE,
        DependencyName  VARCHAR(128) NOT NULL,
        VersionSpec     VARCHAR(64)  NULL,
        Kind            VARCHAR(16)  NOT NULL CONSTRAINT DF_Deps_Kind DEFAULT ('nuget'),
        SourceDocumentId UNIQUEIDENTIFIER NOT NULL,
        SourceRow       INT          NULL,
        CONSTRAINT UQ_Deps UNIQUE (ProjectKey, DependencyName, Kind)
    );
    CREATE INDEX IX_Deps_Name ON dbo.ProjectDependencies (DependencyName, ProjectKey);
END
GO

/* 抽取被拒绝的行：可追溯，别静默丢数据 */
IF OBJECT_ID(N'dbo.IngestRejects', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.IngestRejects
    (
        RejectId   BIGINT IDENTITY(1,1) CONSTRAINT PK_IngestRejects PRIMARY KEY,
        SourcePath NVARCHAR(500) NOT NULL,
        SourceRow  INT           NULL,
        RawText    NVARCHAR(1000) NULL,
        Reason     VARCHAR(64)   NOT NULL,   -- missing_project_col | bad_version | empty_row | unknown_status
        CreatedAt  DATETIME2(3)  NOT NULL CONSTRAINT DF_Rejects_At DEFAULT SYSUTCDATETIME()
    );
END
GO

/* ---------------------------------------------------------------- 视图 */
CREATE OR ALTER VIEW dbo.vw_ProjectOverview
AS
SELECT  p.ProjectKey,
        p.DisplayName,
        p.Owner,
        p.Status,
        p.Runtime,
        p.RuntimeVersion,
        p.Runtime + ':' + p.RuntimeVersion                       AS RuntimeFull,
        p.UpdatedAt,
        p.MentionCount,
        (SELECT COUNT(*) FROM dbo.ProjectDependencies d
          WHERE d.ProjectKey = p.ProjectKey)                     AS DependencyCount,
        (SELECT COUNT(*) FROM dbo.Chunks c
          WHERE c.ProjectKey = p.ProjectKey)                     AS ChunkCount,
        p.SourceDocumentId,
        p.SourceRow
FROM    dbo.Projects AS p;
GO

CREATE OR ALTER VIEW dbo.vw_RuntimeSummary
AS
SELECT  ISNULL(p.Runtime, N'(unknown)')      AS Runtime,
        ISNULL(p.RuntimeVersion, N'(unknown)') AS RuntimeVersion,
        p.Status,
        COUNT(*)                              AS ProjectCount
FROM    dbo.Projects AS p
GROUP BY p.Runtime, p.RuntimeVersion, p.Status;
GO

CREATE OR ALTER VIEW dbo.vw_ArchivedProjects
AS
SELECT  ProjectKey, DisplayName, Owner, RuntimeVersion, UpdatedAt
FROM    dbo.Projects
WHERE   Status IN ('archived', 'legacy');
GO

CREATE OR ALTER VIEW dbo.vw_StaleProjects
AS
SELECT  ProjectKey, DisplayName, Owner, UpdatedAt,
        DATEDIFF(DAY, UpdatedAt, CAST(SYSUTCDATETIME() AS DATE)) AS AgeDays
FROM    dbo.Projects
WHERE   UpdatedAt IS NOT NULL
  AND   DATEDIFF(DAY, UpdatedAt, CAST(SYSUTCDATETIME() AS DATE)) > 180;
GO

/* ---------------------------------------------------------------- 全文索引 */
/* 前置条件：SQL Server 全文检索功能已安装（Developer 版默认有）。
   中文分词不可靠，SearchText 由应用侧预处理：CJK 连续段拆 bigram，英文/标识符保持原词。 */
IF NOT EXISTS (SELECT 1 FROM sys.fulltext_catalogs WHERE name = N'ftInventory')
    CREATE FULLTEXT CATALOG ftInventory AS DEFAULT;
GO

IF NOT EXISTS (SELECT 1 FROM sys.fulltext_indexes WHERE object_id = OBJECT_ID(N'dbo.Chunks'))
BEGIN
    CREATE FULLTEXT INDEX ON dbo.Chunks (SearchText LANGUAGE 1033)
        KEY INDEX PK_Chunks
        WITH CHANGE_TRACKING AUTO, STOPLIST = SYSTEM;
END
GO

/* ------------------------------------------------------------ 只读账号 */
/* 工具通道专用：只读项目清单，读不到文档原文。
   密码用环境变量注入，不要写进仓库。 */
-- CREATE LOGIN rag_reader WITH PASSWORD = N'<随机强密码>', CHECK_POLICY = ON;
-- CREATE USER  rag_reader FOR LOGIN rag_reader;
-- GRANT SELECT ON dbo.Projects               TO rag_reader;
-- GRANT SELECT ON dbo.ProjectDependencies    TO rag_reader;
-- GRANT SELECT ON dbo.vw_ProjectOverview     TO rag_reader;
-- GRANT SELECT ON dbo.vw_RuntimeSummary      TO rag_reader;
-- GRANT SELECT ON dbo.vw_ArchivedProjects    TO rag_reader;
-- GRANT SELECT ON dbo.vw_StaleProjects       TO rag_reader;
-- DENY  SELECT ON dbo.Documents              TO rag_reader;
-- DENY  SELECT ON dbo.Chunks                 TO rag_reader;

/* ------------------------------------------------------------ 冒烟自检 */
SELECT
    VECTOR_DISTANCE('cosine', CAST('[1,2,3]' AS VECTOR(3)), CAST('[1,2,3]' AS VECTOR(3))) AS same_vec,
    VECTOR_DISTANCE('cosine', CAST('[1,0,0]' AS VECTOR(3)), CAST('[0,1,0]' AS VECTOR(3))) AS orthogonal,
    VECTOR_DISTANCE('cosine', CAST('[1,0,0]' AS VECTOR(3)), CAST('[-1,0,0]' AS VECTOR(3))) AS opposite;
GO

/* 提示：VECTOR 索引（DiskANN）在 SQL Server 2025 上仍是 preview，需
   ALTER DATABASE SCOPED CONFIGURATION SET PREVIEW_FEATURES = ON;
   本项目数据量用精确 KNN 即可，D20 再做实验对比。 */

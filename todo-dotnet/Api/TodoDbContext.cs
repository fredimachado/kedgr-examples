using Microsoft.EntityFrameworkCore;

internal sealed class TodoDbContext(DbContextOptions<TodoDbContext> options) : DbContext(options)
{
    internal DbSet<TodoRow> Todos => Set<TodoRow>();

    protected override void OnModelCreating(ModelBuilder modelBuilder)
    {
        var todos = modelBuilder.Entity<TodoRow>();
        todos.ToTable("todos", table =>
        {
            table.HasCheckConstraint(
                "todos_title_length",
                "char_length(title) BETWEEN 1 AND 200");
        });

        todos.HasKey(t => t.Id);
        todos.Property(t => t.Id)
            .HasColumnName("id")
            .UseIdentityAlwaysColumn();

        todos.Property(t => t.Title)
            .HasColumnName("title")
            .HasColumnType("text")
            .IsRequired();

        todos.Property(t => t.Done)
            .HasColumnName("done")
            .IsRequired()
            .HasDefaultValue(false)
            .ValueGeneratedOnAdd();

        todos.Property(t => t.CreatedAt)
            .HasColumnName("created_at")
            .HasColumnType("timestamp with time zone")
            .IsRequired()
            .HasDefaultValueSql("now()")
            .ValueGeneratedOnAdd();

        todos.Property(t => t.UpdatedAt)
            .HasColumnName("updated_at")
            .HasColumnType("timestamp with time zone")
            .IsRequired()
            .HasDefaultValueSql("now()")
            .ValueGeneratedOnAdd();

        // The same index as the Go example's second migration. It also gives this example a schema change to revert.
        todos.HasIndex(t => t.UpdatedAt)
            .HasDatabaseName("todos_done_updated_at_idx")
            .HasFilter("done");
    }
}

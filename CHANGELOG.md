# Changelog

## 0.0.28

### Fixed

- **`where` on the primary key scanned the table.** `where(id: [ids])` already used BatchGetItem, but a scalar `where(id: key)`, `where(id: key).count`, and `where(id: ids, name: 'kept')` fell through to a Scan. A primary-key condition (the key name or `id`, a string, a number, or an array of those) now BatchGets those items and applies the other conditions in memory. A range, a nested path, an explicit index, or a case-insensitive match on the key itself still uses the query or scan it used before.
- **Chaining onto `where(id: [ids])` dropped the ids.** That call returned already-loaded records with no conditions, so `.not(...)`, `.where(...)`, or `.limit(...)` on it scanned the table without the id filter and returned records outside the list. The ids now stay a condition, and the chained relation still reads them with BatchGetItem.

## 0.0.27

### Added

- **Atomic counters: `Model.update_counters`, `#increment!`, `#decrement!`** (Fizzy #2075). `save` SETs the value the record read, so concurrent `opens + 1` saves lost counts and apps hand-wrote `update_item` with `ADD`. These send one UpdateItem that ADDs to the stored value, map names through `to_dynamo_key`, set `updatedAt` (and `createdAt` / `_recent_pk` if missing; `touch: false` skips them), and rebuild the record from `ALL_NEW`.

  ```ruby
  ShareLink.update_counters(id, opens: 1, visitors: 1)          # upserts, like ADD
  ShareLink.update_counters(id, { opens: 1 }, if_exists: true)  # nil when the row is missing
  link.increment!(:opens, :visitors, set: { last_opened_at: t }, set_if_missing: { first_opened_at: t })
  ```

  `increment!` only touches a row that still exists (returns `false` otherwise), and leaves the touched attributes clean. Undeclared names passed to `update_counters` are used verbatim as DynamoDB attribute names. AccessDenied is wrapped in `ActiveItem::AccessDeniedError`.

## 0.0.26

Scope hardening from the Posh Nosh security review (Fizzy #2004). Several of these change behavior; see **Changed**.

### Fixed

- **`accepts_nested_attributes_for` could update or destroy any child by id.** Nested rows were looked up with an unscoped `find`, so a parent could edit or `_destroy` another parent's child. A row whose foreign key isn't this parent's now raises `ActiveItem::RecordNotFound`, and the foreign key can no longer be reassigned through nested attributes (it is stripped and re-asserted on update and create).
- **A mass-assigned `id` redirected an update to another row.** `record.update(params)` with an `id` in the hash wrote the changes onto that other row. Changing the primary key of a persisted record now raises `ActiveItem::ReadonlyAttributeError`; assigning the same id back (form round-trips) is still allowed.
- **`relation.find(id)` only checked the first `where` condition.** Every condition and `where.not` condition is now checked. Conditions that can't be evaluated in Ruby with DynamoDB's semantics (ranges, nested paths) are checked by a filtered query instead. Preloaded (`includes`) and `has_many :through` relations, and `where(id: [...])`, find only among their loaded records. `none.find` and a nil-key association's `find` raise instead of returning any row. Preloaded `has_many` relations also keep the owner condition, so `where`/`exists?`/`reload` on them stay scoped.
- **`ilike: true` loosened every string condition in the relation.** `where(tenant_id: t).where(name: q, ilike: true)` substring-matched `tenant_id` too. ilike now applies per attribute.
- **Creating inside `Model.transaction` silently replaced an existing row.** The transactional put now carries the same `attribute_not_exists` condition as a normal create.
- **Filtered lookups on unindexed attributes made one Scan per item.** `find_by`, `exists?`, `limit`, `count` and uniqueness validation sent the wanted result count as DynamoDB's `Limit`, which applies *before* the filter. `Limit` is now only sent when there is no filter (scan, query, count, fan-out, pagination and `explain`); results are still trimmed to the limit.
- Paginated GSI queries could skip items when a page was trimmed; the next cursor now always resumes after the last returned item.

### Changed

- `where(..., ilike: :name)` / `ilike: [:name, :sku]` names the attributes to match case-insensitively. `ilike: true` still works when that `where` call has exactly one string condition, and raises `ArgumentError` when it has several. `Relation#ilike` is now a boolean; the attribute list is `Relation#ilike_attributes`.
- A transactional create on an existing key now fails the whole transaction with `ActiveItem::TransactionError` at commit, instead of overwriting. Explicit `txn.put(record)` is unchanged (still an upsert); it now also accepts `expression_attribute_names:` alongside `condition:`.
- Nested attributes naming another parent's child raise `ActiveItem::RecordNotFound` from `save`.

## 0.0.25

### Fixed

- **`Relation#first` could return an unrelated record on a preloaded relation.** `where(id: [...])` takes the `batch_find` optimization and returns a Relation that is already loaded with the requested records but whose `conditions` hash is empty. `#first` routed through `limit(1)` → `spawn`, producing a fresh, condition-less relation that scanned the table and returned an arbitrary record — often one belonging to a different owner. `#each`, `#length`, `#to_a`, and `#last` were unaffected, so code that iterated to authorize and then read `relation.first.some_id` would silently pick up a stranger's value. `#first` now reads directly from the loaded records when the relation is already loaded.

## 0.0.24

### Added

- **`ActiveItem.begins_with` for prefix queries** — Pass it as a `where` value. On an index's sort key it goes into the key condition (`begins_with(#sk, :sk_val)`), so DynamoDB reads only the matching items instead of scanning. On any other attribute it becomes a `begins_with` filter, and `where.not` gives `NOT begins_with(...)`. Works with `limit`, `order`, `count`, `explain`, and array (fan-out) partition keys.

  ```ruby
  # GSI PrefixIndex: partition = first 2 letters, sort = whole name (both lowercased)
  Username.where(search_prefix: 'ab', search_name: ActiveItem.begins_with('abe')).limit(10)
  ```

### Changed

- The equality / Range / prefix sort-key condition is now built in one place (`build_sort_key_condition`) instead of five copies in `Relation`.

## 0.0.23

### Added

- **`read_attribute` / `write_attribute`** — ActiveItem now exposes the same attribute primitives as ActiveRecord. `write_attribute(:name, value)` records the change for dirty tracking; `read_attribute(:name)` returns the current value. Custom readers/writers can route through these instead of touching the ivar directly.

### Fixed

- **Custom attribute writers now persist on update, Rails-style** — Overriding a generated writer to coerce or normalize a value no longer silently drops the change. Generated readers/writers are now defined in an included module (like Rails' `GeneratedAttributeMethods`), so a hand-written `def foo=` can call `super` and get dirty tracking for free. Previously, a custom writer that assigned `@foo` directly left the attribute out of the changeset — `save` returned `true` with no error, but the update wrote nothing. Both `super` and `write_attribute` are now supported.

  ```ruby
  class Article < ActiveItem::Base
    attr_accessor :tags, :payload

    # Coerce to an Array, Rails-style: override and call super.
    def tags=(value)
      super(Array(value))
    end

    # Or be explicit with write_attribute.
    def payload=(value)
      write_attribute(:payload, value.is_a?(String) ? value : JSON.generate(value))
    end
  end
  ```

## 0.0.22

### Changed

- **Scoped `find` on associations** — `Relation#find(id)` now enforces association scope, matching Rails behavior. When called on an association (e.g., `@project.epics.find(id)`), it validates that the found record belongs to the association before returning it. If the record exists but belongs to a different parent, `ActiveItem::RecordNotFound` is raised. This prevents accidentally accessing records outside the association scope.

  ```ruby
  # Before: would return the epic even if it belonged to a different project
  @project.epics.find(epic_id)

  # After: raises RecordNotFound if epic.project_id != @project.id
  @project.epics.find(epic_id)
  ```

## 0.0.21

### Added

- **GSI key type validation** — ActiveItem now validates that Global Secondary Index (GSI) key attributes have valid DynamoDB types at write time. Valid types are: String (non-empty), Numeric (Integer, Float, BigDecimal), and Binary (StringIO). Invalid types (Array, Hash, Boolean, Symbol, Date, Time, empty strings) now raise `ActiveItem::InvalidGsiKeyTypeError` immediately, with a helpful error message identifying the attribute and index. This catches common bugs like passing `Date.today` instead of `date.to_s`, or accidentally setting an array where a string was expected.

  ```ruby
  # Raises InvalidGsiKeyTypeError: Item#status has invalid type Array for GSI 'StatusIndex'
  item = Item.new(status: ['a', 'b', 'c'])
  item.save

  # Raises InvalidGsiKeyTypeError for empty strings
  item = Item.new(status: '')
  item.save
  ```

## 0.0.19

### Added

- **`validates_associated`** — Validates that associated records (loaded via `has_many`) are valid before saving the parent. Only checks in-memory/loaded records — does not trigger DB queries for unloaded associations.

- **`accepts_nested_attributes_for`** — Define nested attribute writers for has_many associations. Supports create, update, and destroy of child records through the parent's save. Nested saves are now wrapped in a DynamoDB transaction for atomicity — if any child operation fails, none are committed.

  ```ruby
  class Conversation < ActiveItem::Base
    has_many :messages
    accepts_nested_attributes_for :messages, allow_destroy: true
  end

  conversation.messages_attributes = [
    { role: 'user', body: 'Hello' },
    { id: 'msg-1', body: 'Updated text' },
    { id: 'msg-2', _destroy: true }
  ]
  conversation.save  # atomic: all children created/updated/destroyed together
  ```

- **`Relation#loaded?`** — Check whether a has_many relation's records have been loaded into memory.

## 0.0.18

### Added

- **Transactional saves** — `save`, `save!`, `destroy`, and `destroy!` now automatically enroll in the current transaction when called inside a `Model.transaction` block. This enables an ActiveRecord-style implicit API:

  ```ruby
  Model.transaction do
    record1.save!
    record2.save!
    record3.destroy!
  end
  ```

  All operations are committed atomically at block end. The explicit API (`txn.put(record)`) continues to work for backwards compatibility.

- **RecordInvalid exception** — `save!` now raises `ActiveItem::RecordInvalid` with the record attached, instead of a generic `StandardError`. This matches ActiveRecord behavior.

- **Transaction.active?** — class method to check if code is executing inside a transaction block.

## 0.0.13

### Changed

- **Configuration defaults from ENV** — `table_prefix` now defaults to `ENV['APP_NAME']` and `environment` defaults to `ENV['ENVIRONMENT']` instead of `nil`. Explicit `.configure` calls still override. This eliminates the boilerplate `ActiveItem.configure` block in most Belt apps.

## 0.0.9

### Fixed

- **Pagination cursor loss in `paginated_query_with_index`** — when the 2x overfetch returned all remaining items in a single DynamoDB response (no `LastEvaluatedKey`), the method returned `has_more: false` despite having silently trimmed items. Now builds a synthetic `ExclusiveStartKey` from the last returned item's attributes (table PK + GSI partition/sort keys) to ensure correct pagination.

## 0.0.8

### Added

- **Array partition key fan-out** — `where(partition_key: [val1, val2, ...])` now queries each partition in parallel and merges results, instead of raising `ArgumentError`
- Works with `.to_a`, `.page(cursor, per_page:)`, `.count`, `.order(:desc)`, `.not(...)`, and all other chainable methods
- Pagination uses a `sort_val|id` cursor format for cross-partition consistency
- Thread-pooled execution (max 10 concurrent queries) matching existing `preload_has_many_counts` pattern

## 0.0.7

### Added

- `destroy!` — raises `ActiveItem::RecordNotDestroyed` when the record cannot be destroyed (e.g., callbacks halt the chain)

## 0.0.6

### Added

- `Model.destroy_all` — class-level method that scans the table and calls `destroy` on each record (runs callbacks)
- `Model.delete_all` — class-level method that scans the table and calls `delete` on each record (skips callbacks)

### Fixed

- `delete_all` now correctly skips callbacks (was previously delegating to `destroy_all`)

## 0.0.5

### Fixed

- Fix RuboCop offenses: merge nested conditional in `Base`, remove trailing newline in `version.rb`

### Infrastructure

- Fix CI workflow to trigger on `master` branch (was incorrectly set to `main`)
- Add bundler-audit security scanning to CI pipeline
- Add gem signing with certificate chain for consumer verification

## 0.0.4

### Fixed

- Fix `attribute_was` calling `attribute_in_database` (ActiveRecord-only) — now uses `changed_attributes` from ActiveModel::Dirty

## 0.0.3

### Changed

- Replace custom `validates_length_of`, `validates_numericality_of`, `validates_format_of` with ActiveModel built-ins
- Replace hand-rolled dirty tracking (`@pending_changes`/`@previously_changed`) with `ActiveModel::Dirty`
- Replace manual `ActiveSupport::Callbacks` DSL with `ActiveModel::Callbacks` + `define_model_callbacks`

### Improved

- Add `limit` to `UniquenessValidator` queries (limit 2 when excluding self, `.first` for new records)
- `execute_count_query` now respects `limit_value` and short-circuits pagination
- `check_dependent_associations` uses `limit(1).any?` for restrict checks

## 0.0.2

### Security

- **[Critical]** Pagination cursor validation — decoded JSON is now validated to only contain flat key/value pairs with alphanumeric keys and string/numeric values. Prevents partition traversal via crafted cursors.
- **[Critical]** Remove arbitrary file require from `model_loader.rb` — `safe_constantize_model` now uses `safe_constantize` with class name format validation instead of requiring files from disk.
- **[Medium]** Add jitter to exponential backoff in batch operations to prevent thundering herd.
- **[Low]** Replace `Object.const_get` with `safe_constantize` in `composed_of` to prevent constant hierarchy traversal.

### Fixed

- Fix `set_created_timestamp` callback not setting `@created_at`, causing DynamoDB `Invalid attribute value type` errors on create
- Fix duplicate `id=` method definition (Lint/DuplicateMethods) by using `attr_reader :id` with a custom setter
- Fix duplicate `last` method definition in QueryHelpers
- Fix duplicate branch in Relation `includes` case statement (Lint/DuplicateBranch)
- Use `Comparable#clamp` in Pagination and Relation (Style/ComparableClamp)

### Added

- Documentation comments for all public modules and classes (Style/Documentation)
- `--workdir` option to CI DynamoDB service for `act` compatibility

## 0.0.1

- Initial release
- Core ORM: find, save, create, update, destroy
- Chainable query builder (Relation) with where, not, limit, order, select
- Associations: has_many, belongs_to with dependent options
- Callbacks: before/after save, create, update, destroy, validation
- Dirty tracking: attribute_changed?, changes, previous_changes
- Validations: uniqueness, length, numericality, format (via ActiveModel)
- Transactions: TransactWriteItems and TransactGetItems
- Pagination: cursor-based with PaginatedResult
- Composed of: value object aggregation
- Batch operations: batch_find, batch_write
- Configurable table naming, logger, and DynamoDB client

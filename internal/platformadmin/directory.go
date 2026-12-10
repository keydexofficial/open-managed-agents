package platformadmin

import (
	"net/http"
	"strconv"
	"strings"
	"unicode/utf8"
	"uuid"

	"github.com/go-chi/chi/v5"
	"github.com/superduck-ai/open-managed-agents/internal/db"
)

type page[T any] struct {
	Data       []T    `json:"data"`
	NextCursor string `json:"next_cursor"`
}

func readPage(r *http.Request) (db.PlatformAdminPageQuery, error) {
	v := r.URL.Query()
	q := db.PlatformAdminPageQuery{Query: strings.TrimSpace(v.Get("query")), After: v.Get("cursor"), Limit: 20, OrganizationUUID: chi.URLParam(r, "organizationUuid")}
	if utf8.RuneCountInString(q.Query) > 200 {
		return q, invalid("搜索内容过长")
	}
	if q.After != "" {
		if _, err := uuid.Parse(q.After); err != nil {
			return q, invalid("分页游标无效")
		}
	}
	if raw := v.Get("limit"); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 1 || n > 100 {
			return q, invalid("每页数量必须在 1 至 100 之间")
		}
		q.Limit = n
	}
	q.Limit++
	return q, nil
}

func writePage[T, U any](w http.ResponseWriter, rows []T, limit int, convert func(T) U, key func(T) string) {
	out := page[U]{Data: make([]U, 0, min(len(rows), limit-1))}
	if len(rows) >= limit {
		out.NextCursor = key(rows[limit-2])
		rows = rows[:limit-1]
	}
	for _, row := range rows {
		out.Data = append(out.Data, convert(row))
	}
	respond(w, http.StatusOK, out)
}

func (h *Handler) organizations(w http.ResponseWriter, r *http.Request) {
	query, err := readPage(r)
	if err != nil {
		h.fail(w, r, err)
		return
	}
	rows, err := h.service.db.ListPlatformAdminOrganizations(r.Context(), query)
	if err != nil {
		h.fail(w, r, err)
		return
	}
	writePage(w, rows, query.Limit, organizationDTO, func(a db.PlatformAdminOrganization) string { return a.UUID })
}

func (h *Handler) organization(w http.ResponseWriter, r *http.Request) {
	row, err := h.service.db.GetPlatformAdminOrganization(r.Context(), chi.URLParam(r, "organizationUuid"))
	if err != nil {
		h.fail(w, r, err)
		return
	}
	respond(w, http.StatusOK, organizationDTO(row))
}

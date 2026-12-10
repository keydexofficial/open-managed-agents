package platformadmin

import (
	"time"

	"github.com/superduck-ai/open-managed-agents/internal/db"
)

type Organization struct {
	UUID           string    `json:"uuid"`
	Name           string    `json:"name"`
	Website        string    `json:"website"`
	Industry       string    `json:"industry"`
	Version        int64     `json:"version"`
	MemberCount    int64     `json:"member_count"`
	WorkspaceCount int64     `json:"workspace_count"`
	AdminCount     int64     `json:"admin_count"`
	CreatedAt      time.Time `json:"created_at"`
}

func organizationDTO(r db.PlatformAdminOrganization) Organization {
	return Organization{r.UUID, r.Name, r.Website, r.Industry, r.Version, r.MemberCount, r.WorkspaceCount, r.AdminCount, r.CreatedAt}
}
